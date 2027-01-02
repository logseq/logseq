(* Renders a validated plugin UI tree as host-owned LUI widgets. The tree
   is data decoded through Plugin_ui; events are opaque callback slots
   routed back to the owning plugin runtime by the dispatch function the
   host injects here. The plugin cannot reach pixels, the DOM, or host
   components beyond this closed vocabulary.

   Update model: panels mount once per structural fingerprint. Props that
   the platform can update in place (text content, input value, checkbox
   state, progress) are lensed into the surface signal as reactive props,
   so a plugin re-render that only changes values never remounts nodes —
   in particular a focused input keeps focus while typing. Column, Row, and
   Grid reconcile their children independently via Lui_elements.keyed
   (by Node_key when keyed, Child_index when positional), and Canvas
   reconciles its positioned children by key, so list updates — including
   crossing zero keyed children — keep enclosing scrolls and surviving
   siblings mounted. Changes to static container props or non-container
   tree shape change the fingerprint and remount only the affected subtree. *)

open Lui_elements

type dispatch = slot:int -> args:Json.t -> unit

(* graph-local image resolution is platform host state: native maps
   asset:<path> onto its served resource URL; web keeps the portable
   scheme as a last-resort URL because plugin surfaces are native-first. *)
let asset_url_hook : (string -> string) ref = ref (fun path -> "asset:" ^ path)

let image_url source =
  if String.starts_with ~prefix:"asset:" source then
    !asset_url_hook (String.sub source 6 (String.length source - 6))
  else source

let container_cursor on_press cursor =
  match on_press, cursor with Some _, None -> Some `pointer | _ -> cursor

let container_data_attrs ?layout ~pressable () =
  let attrs =
    match layout with
    | Some token -> [ "data-plugin-layout", token ]
    | None -> []
  in
  let attrs = if pressable then ("data-pressable", "") :: attrs else attrs in
  match attrs with
  | [] -> None
  | _ -> Some attrs

let image_policy_attrs allow_private =
  [ "data-plugin-image-private", if allow_private then "true" else "false" ]

type wheel_handler =
  momentum:bool ->
  x:float -> y:float -> delta_x:float -> delta_y:float ->
  ctrl:bool -> shift:bool -> alt:bool -> meta:bool -> unit

let wheel_handlers : (string, wheel_handler) Hashtbl.t = Hashtbl.create 8
let next_wheel_key = ref 0

let register_wheel_handler scope handler =
  incr next_wheel_key;
  let key = "plugin-canvas-wheel-" ^ string_of_int !next_wheel_key in
  Hashtbl.replace wheel_handlers key handler;
  Signal.on_dispose scope (fun () ->
    match Hashtbl.find_opt wheel_handlers key with
    | Some current when current == handler -> Hashtbl.remove wheel_handlers key
    | Some _ | None -> ());
  key

let dispatch_wheel ?(momentum = false) key ~x ~y ~delta_x ~delta_y ~ctrl ~shift ~alt ~meta =
  match Hashtbl.find_opt wheel_handlers key with
  | Some handler ->
      handler ~momentum ~x ~y ~delta_x ~delta_y ~ctrl ~shift ~alt ~meta;
      true
  | None -> false

let json_string key value = Json.Object [key, Json.String value]
let json_bool key value = Json.Object [key, Json.Bool value]

(* Controlled text inputs need echo reconciliation, not a stale authoritative
   reset: quick typing can queue several change events behind a busy plugin
   invocation, and an echo for an older value must not overwrite characters
   the user has already typed into the focused control. The pending list is
   newest-first; when an echoed value arrives, discard it and every older
   echo while retaining newer typed text. *)
let keep_newer_input_echo value pending =
  let rec scan newer = function
    | [] -> None
    | echo :: older ->
        if echo = value then Some (List.rev newer)
        else scan (echo :: newer) older
  in
  scan [] pending

(* structural identity: node kinds, child counts, and every prop that
   cannot be updated in place. Lensed props (text content/foreground,
   button text, input text/placeholder, checkbox text/checked state,
   progress value, container hover/pressed/cursor styles) are excluded —
   they flow through signals instead. *)
let text_align_of = function
  | Some "center" -> Some `center
  | Some "end" -> Some `end_
  | _ -> None

let white_space_of = function
  | Some "normal" -> Some `normal
  | Some "nowrap" -> Some `nowrap
  | Some "pre-wrap" -> Some `pre_wrap
  | _ -> None

let cross_align_of = function
  | Some "stretch" -> Some `stretch
  | Some "center" -> Some `center
  | Some "end" -> Some `end_
  | Some "start" -> Some `start
  | _ -> None

let main_align_of = function
  | Some "center" -> Some `center
  | Some "end" -> Some `end_
  | Some "space-between" -> Some `space_between
  | Some "start" -> Some `start
  | _ -> None

let canvas_cursor_name (cursor : Plugin_ui.canvas_cursor) =
  match cursor with Plugin_ui.Pencil_cursor -> "pencil"

(* The reference mark-map pencil cursor, percent-encoded for the web inline
   style channel. Native hosts key off data-plugin-cursor instead and own
   the SDL cursor image. *)
let pencil_cursor_css =
  "cursor:url('data:image/svg+xml,%3Csvg%20t%3D%271664251073231%27%20class%3D%27icon%27%20viewBox%3D%270%200%201024%201024%27%20version%3D%271.1%27%20xmlns%3D%27http%3A%2F%2Fwww.w3.org%2F2000%2Fsvg%27%20p-id%3D%279380%27%20width%3D%2716%27%20height%3D%2716%27%3E%3Cpath%20d%3D%27M508.202667%20270.08l245.76%20245.76-337.066667%20337.493333a107.562667%20107.562667%200%200%201-57.6%2029.866667l-202.24%2033.706667a41.386667%2041.386667%200%200%201-7.253333%200.426666%2043.392%2043.392%200%200%201-30.293334-12.8%2043.861333%2043.861333%200%200%201-12.373333-37.546666l33.706667-202.24A107.562667%20107.562667%200%200%201%20170.666667%20607.146667zM866.133333%20157.866667a173.056%20173.056%200%200%200-245.76%200l-51.626666%2051.626666%20245.76%20245.76%2051.626666-51.626666a173.056%20173.056%200%200%200%200-245.76z%27%20fill%3D%27%2341416E%27%20p-id%3D%279381%27%3E%3C%2Fpath%3E%3C%2Fsvg%3E') 0 12,pointer"

let overlay_align_of (alignment : Plugin_ui.overlay_alignment) =
  match alignment with
  | Plugin_ui.Top_leading -> `top_leading
  | Top -> `top
  | Top_trailing -> `top_trailing
  | Leading -> `leading
  | Center -> `center
  | Trailing -> `trailing
  | Bottom_leading -> `bottom_leading
  | Bottom -> `bottom
  | Bottom_trailing -> `bottom_trailing

let overlay_alignment_name (alignment : Plugin_ui.overlay_alignment) =
  match alignment with
  | Plugin_ui.Top_leading -> "top-leading"
  | Top -> "top"
  | Top_trailing -> "top-trailing"
  | Leading -> "leading"
  | Center -> "center"
  | Trailing -> "trailing"
  | Bottom_leading -> "bottom-leading"
  | Bottom -> "bottom"
  | Bottom_trailing -> "bottom-trailing"

let popover_side_of (side : Plugin_ui.popover_side) : Lui_elements.anchor =
  match side with
  | Plugin_ui.Popover_above -> `above
  | Popover_below -> `below
  | Popover_left -> `left
  | Popover_right -> `right

let popover_side_name (side : Plugin_ui.popover_side) =
  match side with
  | Plugin_ui.Popover_above -> "above"
  | Popover_below -> "below"
  | Popover_left -> "left"
  | Popover_right -> "right"

let popover_align_of (align : Plugin_ui.popover_align) : Lui_elements.anchor_alignment =
  match align with
  | Plugin_ui.Popover_start -> `start
  | Popover_center -> `center
  | Popover_end -> `end_

let popover_align_name (align : Plugin_ui.popover_align) =
  match align with
  | Plugin_ui.Popover_start -> "start"
  | Popover_center -> "center"
  | Popover_end -> "end"

let scaled_px zoom n =
  if zoom = 1. then n
  else max 0 (int_of_float (Float.floor ((float_of_int n *. zoom) +. 0.5)))

let scale_split_sizing zoom (sizing : Plugin_ui.split_sizing) : Plugin_ui.split_sizing =
  match sizing with
  | Plugin_ui.Split_fraction _ as s -> s
  | Split_first_width width -> Split_first_width (scaled_px zoom width)

let lui_split_sizing (sizing : Plugin_ui.split_sizing) : Lui_elements.split_sizing =
  match sizing with
  | Plugin_ui.Split_fraction value -> Fraction value
  | Split_first_width width -> First_width (float_of_int width)

let split_resize_args ?(zoom = 1.) (sizing : Plugin_ui.split_sizing) next =
  match sizing with
  | Plugin_ui.Split_fraction _ ->
      let clamped = Float.max 0.05 (Float.min 0.95 next) in
      Json.Object [ "fraction", Json.Number clamped ]
  | Plugin_ui.Split_first_width _ ->
      let logical = if zoom > 0. && zoom <> 1. then next /. zoom else next in
      let clamped = max 40 (min 4096 (int_of_float (Float.round logical))) in
      Json.Object [ "firstWidth", Json.Number (float_of_int clamped) ]

let select_display_text (options : Plugin_ui.select_option array) = function
  | None -> ""
  | Some selected -> (
      match
        Array.find_opt
          (fun (opt : Plugin_ui.select_option) -> opt.opt_value = selected)
          options
      with
      | Some opt -> opt.opt_label
      | None -> "")

let non_empty_label = function
  | Some s when s <> "" -> Some s
  | _ -> None

(* Canvas surfaces are viewport content, not inline content: every
   container on the ancestor chain must participate in flexible layout or
   the canvas' own [grow]/100% frame has no definite space to fill. When
   a container does not author explicit [grow]/[minWidth]/[minHeight],
   the host infers the fill fallback structurally for canvas ancestors
   while letting explicit container props take precedence. *)
let rec subtree_has_canvas node =
  let open Plugin_ui in
  let children nodes = Array.exists subtree_has_canvas nodes in
  match node with
  | Keyed keyed -> subtree_has_canvas keyed.child
  | Canvas _ -> true
  | Column column -> children column.children
  | Row row -> children row.children
  | Grid grid -> children grid.children
  | Overlay overlay -> children overlay.children
  | Button button -> children button.children
  | Aligned aligned -> subtree_has_canvas aligned.child
  | Hoverable hoverable -> subtree_has_canvas hoverable.child
  | Scroll scroll -> subtree_has_canvas scroll.child
  | Drop_target target -> subtree_has_canvas target.target_child
  | Drag_source source -> subtree_has_canvas source.source_child
  | Popover popover -> subtree_has_canvas popover.trigger
  | Split split -> subtree_has_canvas split.first || subtree_has_canvas split.second
  | Text _ | Navigation _ | Text_input _ | Checkbox _ | Date_picker _ | Select _ | Link _ | Image _ | Media _ | Math _ | Divider | Spacer _
  | Progress _ | Block _ | Circle _ | Slider _ | Rich_text _ -> false

let rec fingerprint node buffer =
  let open Plugin_ui in
  let str s = Buffer.add_string buffer s in
  let chr c = Buffer.add_char buffer c in
  let num n = str (string_of_int n) in
  let opt f = function None -> chr '-' | Some v -> f v in
  let flt v = str (string_of_float v) in
  let color c = num (String.length c); chr ':'; str c in
  let fingerprint_children children =
    (* Column, Row, and Grid children reconcile independently through one
       unified Lui_elements.keyed collection (Node_key for keyed children,
       Child_index for positional children). Keeping the container's own
       fingerprint independent of its children means inserting, removing,
       reordering, or crossing the 0 <-> 1 keyed-children boundary never
       remounts the container, an enclosing Scroll, or unchanged siblings
       such as a focused search input. Only the nested canvas presence bit
       stays part of the container fingerprint so ancestor flex_fill reacts
       if a canvas mounts or unmounts inside a descendant. *)
    chr (if Array.exists subtree_has_canvas children then '1' else '0')
  in
  let inline_fp run =
    match run with
    | Inline_text { text; bold; italic; strikethrough; background } ->
        chr 't'; num (String.length text); chr ':'; str text;
        str (if bold then "b" else "-"); str (if italic then "i" else "-");
        str (if strikethrough then "s" else "-");
        opt color background
    | Inline_link { text; badge; target } ->
        chr 'l'; num (String.length text); chr ':'; str text; str (if badge then "b" else "-");
        (match target with
         | Inline_external url -> str "e"; num (String.length url); chr ':'; str url
         | Inline_page name -> str "p"; num (String.length name); chr ':'; str name
         | Inline_block uuid -> str "u"; num (String.length uuid); chr ':'; str uuid)
    | Inline_image { url; alt; width; height; allow_private } ->
        chr 'i'; chr (if allow_private then 'p' else 'u');
        num (String.length url); chr ':'; str url; chr ',';
        num (String.length alt); chr ':'; str alt; chr ','; opt num width; chr ','; opt num height
  in
  match node with
  | Keyed { key; child } ->
      chr 'k'; num (String.length key); chr ':'; str key; chr ',';
      fingerprint child buffer
  | Navigation nav ->
      chr (match nav.kind with Shortcut_dock -> 'J' | Tab_list -> 'W');
      chr (if Option.is_some nav.on_close then '+' else '-');
      chr (if Option.is_some nav.on_reorder then '+' else '-');
      chr (if Option.is_some nav.heading then '+' else '-');
      List.iter (fun action ->
        num (String.length action.action_label); chr ':'; str action.action_label;
        num (String.length action.action_icon); chr ':'; str action.action_icon) nav.heading_actions;
      chr ';'
  | Text { style; _ } ->
      chr 'T';
      opt flt style.size; chr ',';
      opt num style.weight; chr ',';
      opt flt style.line_height; chr ',';
      opt color style.color; chr ',';
      str (if style.mono then "1" else "0"); chr ',';
      opt str style.align; chr ',';
      str (if style.strikethrough then "1" else "0"); chr ',';
      opt num style.max_lines; chr ',';
      opt str style.white_space; chr ',';
      str (if style.ellipsis then "1" else "0")
  | Button { variant; icon; children; on_navigate; navigation_target; _ } ->
      if navigation_target then chr 'F';
      if Option.is_some on_navigate then chr 'N';
      chr 'B'; chr (match variant with
        | Plugin_ui.Default -> 'd' | Primary -> 'p' | Secondary -> 's' | Outline -> 'o'
        | Ghost -> 'g' | Destructive -> 'x'
        | Toned tone -> str (tone_name tone); '!');
      (match icon with None -> chr '-' | Some name -> num (String.length name); chr ':'; str name);
      num (Array.length children);
      Array.iter (fun child -> chr ';'; fingerprint child buffer) children
  | Text_input { search; multiline; on_submit; _ } ->
      chr (if search then 'F' else if multiline then 'A' else 'I'); str (match on_submit with Some _ -> "1" | None -> "0")
  | Checkbox { label; _ } -> chr 'C'; num (String.length label); chr ':'; str label
  | Date_picker { include_time; on_clear; _ } ->
      chr 'Y';
      str (if include_time then "1" else "0");
      str (match on_clear with Some _ -> "1" | None -> "0")
  | Select { label; options; _ } ->
      (* value, placeholder, and disabled flow through signals so selection
         or disable changes update in place without remounting. *)
      chr 'U';
      opt (fun s -> num (String.length s); chr ':'; str s) label; chr ',';
      num (Array.length options);
      Array.iter
        (fun (opt_item : Plugin_ui.select_option) ->
          chr ';';
          num (String.length opt_item.opt_value); chr ':'; str opt_item.opt_value; chr ',';
          num (String.length opt_item.opt_label); chr ':'; str opt_item.opt_label; chr ',';
          opt (fun icon -> num (String.length icon); chr ':'; str icon) opt_item.opt_icon; chr ',';
          chr (if opt_item.opt_disabled then '1' else '0'))
        options
  | Popover { side; align; offset; trigger; _ } ->
      (* open_ and content are excluded so toggling the popover or updating
         its body never remounts the trigger or enclosing pane; content
         reconciles inside the popover via keyed fingerprint. *)
      chr 'p';
      str (popover_side_name side); chr ',';
      str (popover_align_name align); chr ',';
      flt offset; chr ',';
      fingerprint trigger buffer
  | Split { sizing; gap; label; first; second; on_resize } ->
      (* The numeric sizing value flows through sizing_signal so interactive
         divider drags never remount either pane; only the sizing mode stays
         structural. *)
      chr 'Y';
      chr (match sizing with Split_fraction _ -> 'f' | Split_first_width _ -> 'w');
      num gap; chr ',';
      opt (fun s -> num (String.length s); chr ':'; str s) label; chr ',';
      str (match on_resize with Some _ -> "1" | None -> "0"); chr ';';
      fingerprint first buffer; chr ';';
      fingerprint second buffer
  | Link { label; url_target } ->
      chr 'L';
      num (String.length label); chr ':'; str label;
      num (String.length url_target); chr ':'; str url_target
  | Image { image_source; image_allow_private; alt; width; height; min_width; min_height; max_width; max_height } ->
      chr 'R'; chr (if image_allow_private then 'p' else 'u');
      num (String.length image_source); chr ':'; str image_source; chr ',';
      num (String.length alt); chr ':'; str alt; chr ',';
      opt num width; chr ','; opt num height; chr ',';
      opt num min_width; chr ','; opt num min_height; chr ',';
      opt num max_width; chr ','; opt num max_height
  | Media { media_kind; media_source; media_allow_private; width; height } ->
      chr 'E'; chr (match media_kind with Plugin_ui.Audio_media -> 'a' | Plugin_ui.Video_media -> 'v');
      chr (if media_allow_private then 'p' else 'u');
      num (String.length media_source); chr ':'; str media_source; chr ',';
      opt num width; chr ','; opt num height
  | Math { tex; display; color = math_color; font_size } ->
      chr 'X';
      num (String.length tex); chr ':'; str tex;
      str (if display then "1" else "0");
      opt color math_color; chr ','; opt (fun value -> str (string_of_float value)) font_size
  | Circle { diameter; fill; stroke; stroke_width } ->
      chr 'O'; num diameter; chr ','; color fill; chr ',';
      opt color stroke; chr ','; flt stroke_width
  | Slider { label; _ } ->
      chr 'V'; num (String.length label); chr ':'; str label
  | Overlay { alignment; children } ->
      chr 'Z'; str (overlay_alignment_name alignment); chr ',';
      num (Array.length children);
      Array.iter (fun child -> chr ';'; fingerprint child buffer) children
  | Aligned { alignment; child } ->
      chr 'A'; str (overlay_alignment_name alignment); chr ','; fingerprint child buffer
  | Hoverable { child; _ } ->
      chr 'H'; fingerprint child buffer
  | Column { layout; gap; padding; padding_horizontal; padding_vertical; main; cross; background; border_color; border_width; corner_radius; shadow; width; min_width; max_width; height; min_height; max_height; width_viewport; height_viewport; grow; shrink; flex_basis; on_press; on_context_menu; children; _ } ->
      chr 'M'; opt str layout; chr ','; num gap; chr ','; num padding; chr ',';
      opt num padding_horizontal; chr ','; opt num padding_vertical; chr ',';
      opt str main; chr ','; opt str cross; chr ','; opt color background; chr ','; opt color border_color; chr ',';
      num border_width; chr ','; num corner_radius; chr ','; str (if shadow then "1" else "0"); chr ',';
      opt num width; chr ','; opt num min_width; chr ','; opt num max_width; chr ',';
      opt num height; chr ','; opt num min_height; chr ','; opt num max_height; chr ',';
      opt flt width_viewport; chr ','; opt flt height_viewport; chr ',';
      opt flt grow; chr ','; opt flt shrink; chr ','; opt num flex_basis; chr ',';
      chr (if Option.is_some on_press then '1' else '0');
      chr (if Option.is_some on_context_menu then '1' else '0'); chr ',';
      fingerprint_children children
  | Row { gap; padding; padding_horizontal; padding_vertical; main; cross; background; border_color; border_width; corner_radius; shadow; width; min_width; max_width; height; min_height; max_height; width_viewport; height_viewport; grow; shrink; flex_basis; flex_wrap; on_press; on_context_menu; children; _ } ->
      chr 'R'; num gap; chr ','; num padding; chr ',';
      opt num padding_horizontal; chr ','; opt num padding_vertical; chr ',';
      opt str main; chr ','; opt str cross; chr ','; opt color background; chr ','; opt color border_color; chr ',';
      num border_width; chr ','; num corner_radius; chr ','; str (if shadow then "1" else "0"); chr ',';
      opt num width; chr ','; opt num min_width; chr ','; opt num max_width; chr ',';
      opt num height; chr ','; opt num min_height; chr ','; opt num max_height; chr ',';
      opt flt width_viewport; chr ','; opt flt height_viewport; chr ',';
      opt flt grow; chr ','; opt flt shrink; chr ','; opt num flex_basis; chr ',';
      str (if flex_wrap then "1" else "0"); chr ',';
      chr (if Option.is_some on_press then '1' else '0');
      chr (if Option.is_some on_context_menu then '1' else '0'); chr ',';
      fingerprint_children children
  | Grid { columns; gap; padding; cross; min_width; min_height; grow; children } ->
      chr 'G'; num columns; chr ','; num gap; chr ','; num padding; chr ',';
      opt str cross; chr ','; opt num min_width; chr ','; opt num min_height; chr ',';
      opt flt grow; chr ',';
      fingerprint_children children
  | Scroll { viewport = Some (anchor, _); _ } -> str (if anchor = `End then "Se" else "Ss")
  | Scroll { child; orientation; viewport = None } -> chr 'S'; chr (match orientation with Plugin_ui.Scroll_vertical -> 'v' | Plugin_ui.Scroll_horizontal -> 'h'); fingerprint child buffer
  | Divider -> chr 'D'
  | Spacer { size } -> (
      chr 's';
      match size with
      | Px n -> num n
      | Fraction f -> flt f
      | Hug -> chr 'h')
  | Progress _ -> chr 'P'
  | Block { uuid; editable } ->
      chr 'K';
      num (String.length uuid); chr ':'; str uuid;
      str (if editable then "1" else "0")
  | Rich_text { runs } ->
      chr 'Q'; num (Array.length runs); Array.iter (fun run -> chr ';'; inline_fp run) runs
  | Drop_target { target_key; target_group; target_child } ->
      chr 'd'; num (String.length target_key); chr ':'; str target_key; chr ',';
      num (String.length target_group); chr ':'; str target_group; chr ',';
      fingerprint target_child buffer
  | Drag_source { source_key; source_group; activation_delay_ms; activation_tolerance_px; source_child; _ } ->
      chr 'g'; num (String.length source_key); chr ':'; str source_key; chr ',';
      num (String.length source_group); chr ':'; str source_group; chr ',';
      num activation_delay_ms; chr ','; num activation_tolerance_px; chr ',';
      fingerprint source_child buffer
  | Canvas { children = _; background; offset_x; offset_y; scale; pan_enabled; zoom_enabled; cursor; on_pointer; on_wheel; on_viewport; on_measure } ->
      (* canvas children are deliberately EXCLUDED: they reconcile through
         the keyed collection inside the canvas renderer, so a child
         update (a pen stroke gaining points mid-gesture) never remounts
         the canvas element itself. Remounting the canvas mid-gesture
         kills the native view holding the pointer capture — the up event
         then never reaches the plugin, the stroke never commits, and the
         next down replaces the in-progress stroke (observed on device as
         earlier strokes vanishing and undo having nothing to pop). *)
      chr 'N';
      opt color background; chr ','; flt offset_x; chr ','; flt offset_y; chr ','; flt scale; chr ',';
      str (if pan_enabled then "1" else "0"); chr ',';
      str (if zoom_enabled then "1" else "0"); chr ',';
      opt (fun value -> str (canvas_cursor_name value)) cursor; chr ',';
      str (match on_pointer with Some _ -> "1" | None -> "0");
      str (match on_wheel with Some _ -> "1" | None -> "0");
      str (match on_viewport with Some _ -> "1" | None -> "0");
      str (match on_measure with Some _ -> "1" | None -> "0")

let fingerprint_string node =
  let buffer = Buffer.create 256 in
  fingerprint node buffer;
  Buffer.contents buffer

(* per-child keyed identity: the child's stable key PLUS everything the
   renderer cannot lens in place. A content change therefore remounts
   only that child inside the keyed collection — the canvas element and
   its sibling children (including any native view mid-pointer-capture)
   are undisturbed. Node x/y stay excluded: coordinate-only relayouts
   flow through the lensed position signals. Vector layers and paths
   exclude geometry and colors as well: their PaintOps, size and insets
   update in place on a single Paint node without remounting. *)
let canvas_child_identity (child : Plugin_ui.canvas_child) =
  match child with
  | Plugin_ui.Canvas_node { key; measure; child; _ } ->
      let buffer = Buffer.create 128 in
      Buffer.add_char buffer 'n';
      Buffer.add_string buffer key; Buffer.add_char buffer ',';
      Buffer.add_string buffer (if measure then "1" else "0");
      Buffer.add_char buffer ',';
      fingerprint child buffer;
      (key, Buffer.contents buffer)
  | Plugin_ui.Canvas_path { key; _ } -> (key, "p")
  | Plugin_ui.Canvas_layer { key; _ } -> (key, "l")

(* Lens paths are positional inside ordinary containers, while canvas
   children and keyed children inside Column/Row/Grid are addressed by
   their stable key. A keyed child can move to another index when siblings
   mount, unmount or reorder; addressing it by key keeps every lensed prop,
   block embed scope and callback slot bound to the right subtree. *)
type path_segment =
  | Child_index of int
  | Canvas_key of string
  | Node_key of string

type path = path_segment list

let compare_path_segment a b =
  match a, b with
  | Child_index i, Child_index j -> Int.compare i j
  | Child_index _, (Canvas_key _ | Node_key _) -> -1
  | (Canvas_key _ | Node_key _), Child_index _ -> 1
  | Canvas_key x, Canvas_key y -> String.compare x y
  | Canvas_key _, Node_key _ -> -1
  | Node_key _, Canvas_key _ -> 1
  | Node_key x, Node_key y -> String.compare x y

let find_keyed_child children key =
  Array.find_opt (fun child -> Plugin_ui.node_key child = Some key) children

let rec at_path root path =
  let open Plugin_ui in
  match root with
  | Keyed { child; _ } -> at_path child path
  | _ -> (
      match path with
      | [] -> Some root
      | segment :: rest -> (
          match segment, root with
          | Child_index index, Column column when index >= 0 && index < Array.length column.children ->
              at_path column.children.(index) rest
          | Child_index index, Row row when index >= 0 && index < Array.length row.children ->
              at_path row.children.(index) rest
          | Child_index index, Grid grid when index >= 0 && index < Array.length grid.children ->
              at_path grid.children.(index) rest
          | Node_key key, Column column -> (
              match find_keyed_child column.children key with
              | Some child -> at_path child rest
              | None -> None)
          | Node_key key, Row row -> (
              match find_keyed_child row.children key with
              | Some child -> at_path child rest
              | None -> None)
          | Node_key key, Grid grid -> (
              match find_keyed_child grid.children key with
              | Some child -> at_path child rest
              | None -> None)
          | Child_index index, Overlay overlay when index >= 0 && index < Array.length overlay.children ->
              at_path overlay.children.(index) rest
          | Child_index index, Button button when index >= 0 && index < Array.length button.children ->
              at_path button.children.(index) rest
          | Child_index 0, Scroll scroll -> at_path scroll.child rest
          | Child_index 0, Aligned aligned -> at_path aligned.child rest
          | Child_index 0, Hoverable hoverable -> at_path hoverable.child rest
          | Child_index 0, Drop_target target -> at_path target.target_child rest
          | Child_index 0, Drag_source source -> at_path source.source_child rest
          | Child_index 0, Popover popover -> at_path popover.trigger rest
          | Child_index 1, Popover popover -> at_path popover.content rest
          | Child_index 0, Split split -> at_path split.first rest
          | Child_index 1, Split split -> at_path split.second rest
          | Canvas_key key, Canvas canvas -> (
              match
                Array.find_opt
                  (fun child -> match child with
                    | Canvas_node positioned -> positioned.key = key
                    | Canvas_path _ | Canvas_layer _ -> false)
                  canvas.children
              with
              | Some (Canvas_node { child; _ }) -> at_path child rest
              | _ -> None)
          | _ -> None))

let path_scope_segment = function
  | Child_index index -> "i" ^ string_of_int index
  | Canvas_key key -> "k" ^ string_of_int (String.length key) ^ "-" ^ key
  | Node_key key -> "n" ^ string_of_int (String.length key) ^ "-" ^ key

(* host outliner embed: the plugin names a block, the host loads the
   subtree once, keeps it fresh through sync broadcasts, and renders it
   with the same machinery panes use — editing included. The embed
   registers its scope as an editor block source so selection/collapse
   semantics match every other embedded surface. *)
let block_embed path uuid editable =
  Lui_elements.scoped (fun ctx ->
    let scheduler = ctx.Lui_ui.ui_scheduler in
    let cell = Signal.state scheduler None in
    let scope =
      "plugin-block-" ^ uuid ^ "-"
      ^ String.concat "-" (List.map path_scope_segment path) in
    let loaded_uuids = ref [uuid] in
    let reload () =
      let open Js.Promise in
      ignore
        (Runtime.invoke2 "thread-api/get-blocks" (Wire.String (Runtime.repo ()))
           (Wire.Array
              [ Wire.Map
                  [ Wire.String "id", Wire.Uuid uuid
                  ; Wire.String "opts", Wire.Map
                      [ Wire.Keyword "children?", Wire.Bool true
                      ; Wire.Keyword "include-collapsed-children?", Wire.Bool true ] ] ])
        |> then_ (fun w ->
               (match Wire.elems w with
                | [ pair ] -> (
                    match Wire.block_of_pair pair with
                    | Some blk ->
                        let b =
                          match Decode.nest_get_blocks pair with
                          | Some wire -> Decode.block_of_wire wire
                          | None -> Decode.block_of_wire blk in
                        let rec collect (b : Model.block) acc =
                          let acc =
                            match b.Model.block_uuid with
                            | Some u -> u :: acc | None -> acc in
                          List.fold_right collect (Editor_state.children_of b) acc
                        in
                        loaded_uuids := collect b [];
                        Runtime.signal_set cell (Some b)
                    | None ->
                        loaded_uuids := [uuid];
                        Runtime.signal_set cell None)
                | _ ->
                    loaded_uuids := [uuid];
                    Runtime.signal_set cell None);
               resolve ())) in
    reload ();
    let sub = Runtime.on_sync (fun affected ->
      if affected = [] then reload ()
      else
        (* entity keys cover datoms on the blocks themselves; children
           keys cover membership — inserting a child never touches the
           parent's entity datoms (children is a reverse ref), so the
           worker emits [:children parent-uuid] instead *)
        let hit uuid =
          List.mem (Subs_state.watch_key_uuid "entity" uuid) affected
          || List.mem (Subs_state.watch_key_uuid "children" uuid) affected
        in
        if List.exists hit !loaded_uuids then reload ()) in
    Editor_state.add_block_source ~scope ~kind:Editor_state.Outliner (fun () ->
      match Signal.get (Signal.value cell) with Some b -> [ b ] | None -> []);
    Signal.on_dispose ctx.Lui_ui.ui_scope (fun () ->
      Runtime.off_sync sub;
      Editor_state.remove_block_source ~scope);
    let test = Logseq_el.own ctx (Signal.map Option.is_some (Signal.value cell)) in
    if_ ~test
      (Lui_elements.scoped (fun ctx2 ->
        let block_signal =
          Logseq_el.own ctx2 (Signal.map (function
            | Some b -> b
            | None -> assert false) (Signal.value cell)) in
        Tree.block_row_sig ~scope ~editable ~library:false block_signal)))

(* circle geometry uses the standard four-cubic approximation. Fill and
   stroke share one closed subpath; painting remains a host vector op even
   when the circle is nested inside a declarative button. *)
let circle_kappa = 0.5522847498307936

let circle_path_commands cx cy radius : Lui_elements.paint_path_command list =
  let kappa = circle_kappa *. radius in
  [ Move_to (cx +. radius, cy)
  ; Cubic_to
      (cx +. radius, cy +. kappa, cx +. kappa, cy +. radius, cx, cy +. radius)
  ; Cubic_to
      (cx -. kappa, cy +. radius, cx -. radius, cy +. kappa, cx -. radius, cy)
  ; Cubic_to
      (cx -. radius, cy -. kappa, cx -. kappa, cy -. radius, cx, cy -. radius)
  ; Cubic_to
      (cx +. kappa, cy -. radius, cx +. radius, cy -. kappa, cx +. radius, cy)
  ; Close ]

let resolved_color color =
  Option.value ~default:color (Ui_theme.semantic_color_var color)

let resolved_color_opt = Option.map resolved_color

let circle_commands diameter : Lui_elements.paint_path_command list =
  let radius = float_of_int diameter /. 2. in
  circle_path_commands radius radius radius

let rect_path_commands x y width height radius : Lui_elements.paint_path_command list =
  let open Lui_paint_ops in
  let r = Float.min radius (Float.min (width /. 2.) (height /. 2.)) in
  let x1 = x +. width and y1 = y +. height in
  if r <= 0. then
    [ Move_to (x, y)
    ; Line_to (x1, y)
    ; Line_to (x1, y1)
    ; Line_to (x, y1)
    ; Close ]
  else
    let k = circle_kappa *. r in
    let horiz = width > 2. *. r in
    let vert = height > 2. *. r in
    let ops = ref [ Move_to (x +. r, y) ] in
    let push cmd = ops := cmd :: !ops in
    if horiz then push (Line_to (x1 -. r, y));
    push (Cubic_to (x1 -. r +. k, y, x1, y +. r -. k, x1, y +. r));
    if vert then push (Line_to (x1, y1 -. r));
    push (Cubic_to (x1, y1 -. r +. k, x1 -. r +. k, y1, x1 -. r, y1));
    if horiz then push (Line_to (x +. r, y1));
    push (Cubic_to (x +. r -. k, y1, x, y1 -. r +. k, x, y1 -. r));
    if vert then push (Line_to (x, y +. r));
    push (Cubic_to (x, y +. r -. k, x +. r -. k, y, x +. r, y));
    push Close;
    List.rev !ops

let circle_element diameter fill stroke stroke_width =
  let commands = circle_commands diameter in
  let fill_op = Lui_elements.fill_path ~commands ~color:(resolved_color fill) in
  let ops =
    match stroke with
    | Some stroke when stroke_width > 0. ->
        [ fill_op
        ; Lui_elements.stroke_path ~commands ~color:(resolved_color stroke) ~width:stroke_width ~cap:`round ~join:`round ]
    | _ -> [ fill_op ]
  in
  Ui_components.with_props
    [ Ui_components.Prop.pointer_enabled false ]
    (Lui_elements.paint ~width:(max 1 diameter) ~height:(max 1 diameter) ~ops [])

(* [render_signaled dispatch tree_s path node] renders [node] — the shape
   at mount time — binding lensed props reactively into [tree_s]. Paths
   are child indexes inside ordinary containers and stable keys inside
   canvases; a lens falls back to the mount-time value if the shape ever
   mismatches (a fingerprint change remounts first, so this is only a
   transient-delivery guard).

   Callback slots are resolved lazily at event time from the latest tree:
   a re-render that swaps a handler closure (new slot, same shape) must
   not leave the control invoking the stale mount-time slot. *)
let slot_at tree path extract =
  match at_path tree path with
  | Some node_at_path -> extract node_at_path
  | None -> None

let positioned_element x y elem =
  Ui_components.with_props
    [ Ui_components.Prop.position `absolute
    ; Ui_components.Prop.inset_left x
    ; Ui_components.Prop.inset_top y ]
    elem

let positioned_element_signal x_signal y_signal elem =
  Ui_components.with_signal_props
    [ Ui_components.Prop.s_inset_left x_signal
    ; Ui_components.Prop.s_inset_top y_signal ]
    (Ui_components.with_props [ Ui_components.Prop.position `absolute ] elem)

let positioned_canvas_node ?on_frame key x y elem =
  positioned_element x y (box ~key ~style_class:"plugin-canvas-child" ?on_frame [elem])

let positioned_canvas_node_signal ?on_frame key x_signal y_signal elem =
  positioned_element_signal x_signal y_signal
    (box ~key ~style_class:"plugin-canvas-child" ?on_frame [elem])

(* connector and batched-layer paint: typed vector paint primitives.
   Commands and shapes are authored relative to the child origin; each
   paint element is sized to the conservative bbox (curve control points
   included) padded by each shape's stroke margin, with coordinates
   re-authored in that local frame so native backends never clip visible
   ink. Reactive layers and paths drive InsetLeft/InsetTop/WidthValue/
   HeightValue/PaintOps via signals on a single Paint node, so pan, zoom,
   and shape updates never remount the node. *)
let lui_command (command : Plugin_ui.path_command) : Lui_elements.paint_path_command =
  match command with
  | Move_to { x; y } -> Move_to (x, y)
  | Line_to { x; y } -> Line_to (x, y)
  | Cubic_to { x1; y1; x2; y2; x; y } -> Cubic_to (x1, y1, x2, y2, x, y)
  | Close -> Close

let path_bbox commands =
  Array.fold_left
    (fun acc (command : Plugin_ui.path_command) ->
      let grow x y acc =
        match acc with
        | None -> Some (x, y, x, y)
        | Some (minx, miny, maxx, maxy) ->
            Some
              ( Float.min minx x, Float.min miny y, Float.max maxx x,
                Float.max maxy y )
      in
      match command with
      | Move_to { x; y } | Line_to { x; y } -> grow x y acc
      | Cubic_to { x1; y1; x2; y2; x; y } ->
          acc |> grow x1 y1 |> grow x2 y2 |> grow x y
      | Close -> acc)
    None commands

let grow_bbox acc minx miny maxx maxy =
  match acc with
  | None -> Some (minx, miny, maxx, maxy)
  | Some (ax0, ay0, ax1, ay1) ->
      Some
        ( Float.min ax0 minx
        , Float.min ay0 miny
        , Float.max ax1 maxx
        , Float.max ay1 maxy )

let stroke_half_width stroke stroke_width =
  match stroke with
  | Some _ when stroke_width > 0. -> stroke_width /. 2.
  | _ -> 0.

let shape_bbox acc (shape : Plugin_ui.paint_shape) =
  match shape with
  | Shape_circle { cx; cy; r; stroke; stroke_width; _ } ->
      let pad = r +. stroke_half_width stroke stroke_width in
      grow_bbox acc (cx -. pad) (cy -. pad) (cx +. pad) (cy +. pad)
  | Shape_rect { x; y; width; height; stroke; stroke_width; _ } ->
      let hs = stroke_half_width stroke stroke_width in
      grow_bbox acc (x -. hs) (y -. hs) (x +. width +. hs) (y +. height +. hs)
  | Shape_line { x1; y1; x2; y2; stroke_width; _ } ->
      let hs = if stroke_width > 0. then stroke_width /. 2. else 0. in
      grow_bbox acc
        (Float.min x1 x2 -. hs) (Float.min y1 y2 -. hs)
        (Float.max x1 x2 +. hs) (Float.max y1 y2 +. hs)
  | Shape_path { commands; stroke; stroke_width; _ } -> (
      match path_bbox commands with
      | None -> acc
      | Some (minx, miny, maxx, maxy) ->
          let hs = stroke_half_width stroke stroke_width in
          grow_bbox acc (minx -. hs) (miny -. hs) (maxx +. hs) (maxy +. hs))

type compiled_paint_box = {
  box_origin_x : float;
  box_origin_y : float;
  box_width : int;
  box_height : int;
  box_ops : Lui_elements.paint_operation list;
}

let empty_paint_box =
  { box_origin_x = 0.; box_origin_y = 0.; box_width = 1; box_height = 1; box_ops = [] }

let transform_command minx miny zoom (command : Plugin_ui.path_command) : Lui_elements.paint_path_command =
  let tx x = ((x -. minx) *. zoom) +. 1. in
  let ty y = ((y -. miny) *. zoom) +. 1. in
  match command with
  | Move_to { x; y } -> Move_to (tx x, ty y)
  | Line_to { x; y } -> Line_to (tx x, ty y)
  | Cubic_to { x1; y1; x2; y2; x; y } ->
      Cubic_to (tx x1, ty y1, tx x2, ty y2, tx x, ty y)
  | Close -> Close

let compile_paint_layer origin_x origin_y shapes zoom =
  if Array.length shapes = 0 then empty_paint_box
  else
    match Array.fold_left shape_bbox None shapes with
    | None -> empty_paint_box
    | Some (minx, miny, maxx, maxy) ->
        let box_origin_x = ((origin_x +. minx) *. zoom) -. 1. in
        let box_origin_y = ((origin_y +. miny) *. zoom) -. 1. in
        let box_width =
          max 1 (int_of_float (Float.ceil (((maxx -. minx) *. zoom) +. 2.)))
        in
        let box_height =
          max 1 (int_of_float (Float.ceil (((maxy -. miny) *. zoom) +. 2.)))
        in
        let tx x = ((x -. minx) *. zoom) +. 1. in
        let ty y = ((y -. miny) *. zoom) +. 1. in
        let ops = ref [] in
        let push op = ops := op :: !ops in
        let push_fill_stroke commands ~fill ~stroke ~stroke_width ~join =
          (match fill with
           | Some color -> push (Lui_elements.fill_path ~commands ~color:(resolved_color color))
           | None -> ());
          match stroke with
          | Some color when stroke_width > 0. ->
              push
                (Lui_elements.stroke_path ~commands ~color:(resolved_color color)
                   ~width:(stroke_width *. zoom) ~cap:`round ~join)
          | _ -> ()
        in
        Array.iter
          (fun (shape : Plugin_ui.paint_shape) ->
            match shape with
            | Shape_circle { cx; cy; r; fill; stroke; stroke_width } ->
                let commands = circle_path_commands (tx cx) (ty cy) (r *. zoom) in
                push_fill_stroke commands ~fill ~stroke ~stroke_width ~join:`round
            | Shape_rect { x; y; width; height; radius; fill; stroke; stroke_width } ->
                let commands =
                  rect_path_commands (tx x) (ty y) (width *. zoom) (height *. zoom)
                    (radius *. zoom)
                in
                let join = if radius > 0. then `round else `miter in
                push_fill_stroke commands ~fill ~stroke ~stroke_width ~join
            | Shape_line { x1; y1; x2; y2; stroke; stroke_width } ->
                if stroke_width > 0. then
                  push
                    (Lui_elements.stroke_path
                       ~commands:[ Move_to (tx x1, ty y1); Line_to (tx x2, ty y2) ]
                       ~color:(resolved_color stroke) ~width:(stroke_width *. zoom)
                       ~cap:`round ~join:`round)
            | Shape_path { commands; fill; stroke; stroke_width } ->
                let mapped =
                  Array.to_list commands
                  |> List.map (transform_command minx miny zoom)
                in
                push_fill_stroke mapped ~fill ~stroke ~stroke_width ~join:`round)
          shapes;
        { box_origin_x; box_origin_y; box_width; box_height; box_ops = List.rev !ops }

let compile_paint_path origin_x origin_y commands stroke stroke_width zoom =
  compile_paint_layer origin_x origin_y
    [| Plugin_ui.Shape_path { commands; fill = None; stroke = Some stroke; stroke_width } |]
    zoom

let compile_canvas_layer (child : Plugin_ui.canvas_child) zoom =
  match child with
  | Plugin_ui.Canvas_layer { x; y; shapes; _ } -> compile_paint_layer x y shapes zoom
  | _ -> empty_paint_box

let compile_canvas_path (child : Plugin_ui.canvas_child) zoom =
  match child with
  | Plugin_ui.Canvas_path { x; y; commands; stroke; stroke_width; _ } ->
      compile_paint_path x y commands stroke stroke_width zoom
  | _ -> empty_paint_box

let static_paint_element key style_class offset_x offset_y compiled =
  if compiled.box_ops = [] then []
  else
    [ positioned_element (offset_x +. compiled.box_origin_x) (offset_y +. compiled.box_origin_y)
        (Ui_components.with_props
           [ Ui_components.Prop.pointer_enabled false ]
           (Lui_elements.paint ~key ~style_class
              ~width:compiled.box_width ~height:compiled.box_height
              ~ops:compiled.box_ops [])) ]

let reactive_paint_element ctx viewport_s zoom_s item_s key style_class compile =
  let own s = Signal.own_signal ctx.Lui_ui.ui_scope s in
  let stable_item_s = own (Signal.cutoff ( = ) item_s) in
  let compiled_s = own (Signal.map2 compile stable_item_s zoom_s) in
  let x_signal =
    own
      (Signal.cutoff Float.equal
         (own
            (Signal.map2
               (fun (offset_x, _, _) compiled -> offset_x +. compiled.box_origin_x)
               viewport_s compiled_s)))
  in
  let y_signal =
    own
      (Signal.cutoff Float.equal
         (own
            (Signal.map2
               (fun (_, offset_y, _) compiled -> offset_y +. compiled.box_origin_y)
               viewport_s compiled_s)))
  in
  let width_signal =
    own (Signal.cutoff Int.equal (own (Signal.map (fun compiled -> compiled.box_width) compiled_s)))
  in
  let height_signal =
    own (Signal.cutoff Int.equal (own (Signal.map (fun compiled -> compiled.box_height) compiled_s)))
  in
  let ops_signal =
    own (Signal.map (fun compiled -> compiled.box_ops) compiled_s)
  in
  let initial = Signal.get compiled_s in
  Ui_parts.float_prop Lui_protocol.InsetLeft ~value_signal:x_signal
    (Ui_parts.float_prop Lui_protocol.InsetTop ~value_signal:y_signal
       (Ui_parts.int_prop Lui_protocol.WidthValue ~value_signal:width_signal
          (Ui_parts.int_prop Lui_protocol.HeightValue ~value_signal:height_signal
             (Ui_components.with_props
                [ Ui_components.Prop.position `absolute
                ; Ui_components.Prop.pointer_enabled false ]
                (Lui_elements.paint ~key ~style_class
                   ~width:initial.box_width ~height:initial.box_height
                   ~ops:initial.box_ops ~ops_signal [])))))

let canvas_container ?key ?background ?wheel_key ?plugin_cursor ?on_pointer_down ?on_pointer_move ?on_pointer_up ?on_pointer_cancel children =
  let data_attrs =
    match wheel_key with
    | Some key -> [ "data-plugin-canvas-wheel", key ]
    | None -> []
  in
  let data_attrs =
    match plugin_cursor with
    | Some "pencil" ->
        data_attrs @ [ "data-plugin-cursor", "pencil"; "style", pencil_cursor_css ]
    | Some cursor -> data_attrs @ [ "data-plugin-cursor", cursor ]
    | None -> data_attrs
  in
  Ui_components.with_props
    [ Ui_components.Prop.position `relative
    ; Ui_components.Prop.overflow `hidden ]
    (box ?key ~grow:1. ~min_width:0 ~min_height:0 ~container_relative_frame:`both ?background
       ~style_class:"plugin-canvas" ~pointer_capture:true ~data_attrs
       ?on_pointer_down ?on_pointer_move ?on_pointer_up ?on_pointer_cancel children)

let context_menu_args (detail : Lui_protocol.pointer_detail) =
  let open Lui_protocol in
  Json.Object
    [ "x", Json.Number detail.x
    ; "y", Json.Number detail.y
    ; "button", Json.Number (float_of_int detail.button)
    ; "ctrl", Json.Bool (detail.modifiers land 1 <> 0)
    ; "shift", Json.Bool (detail.modifiers land 2 <> 0)
    ; "meta", Json.Bool (detail.modifiers land 4 <> 0)
    ; "alt", Json.Bool (detail.modifiers land 16 <> 0) ]

let canvas_pointer_args phase previous x y detail =
  let open Lui_protocol in
  let delta_x, delta_y =
    match previous with
    | Some (px, py) -> x -. px, y -. py
    | None -> 0., 0.
  in
  Json.Object
    [ "type", Json.String phase
    ; "x", Json.Number x
    ; "y", Json.Number y
    ; "deltaX", Json.Number delta_x
    ; "deltaY", Json.Number delta_y
    ; "button", Json.Number (float_of_int detail.button)
    ; "ctrl", Json.Bool (detail.modifiers land 1 <> 0)
    ; "shift", Json.Bool (detail.modifiers land 2 <> 0)
    ; "meta", Json.Bool (detail.modifiers land 4 <> 0)
    ; "alt", Json.Bool false ]

let world_point viewport detail =
  let offset_x, offset_y, scale = viewport in
  ( (detail.Lui_protocol.x -. offset_x) /. scale
  , (detail.Lui_protocol.y -. offset_y) /. scale )

let viewport_args viewport =
  let offset_x, offset_y, scale = viewport in
  Json.Object
    [ "offsetX", Json.Number offset_x
    ; "offsetY", Json.Number offset_y
    ; "scale", Json.Number scale ]

let wheel_args ~x ~y ~delta_x ~delta_y ~ctrl ~shift ~alt ~meta =
  Json.Object
    [ "x", Json.Number x
    ; "y", Json.Number y
    ; "deltaX", Json.Number delta_x
    ; "deltaY", Json.Number delta_y
    ; "ctrl", Json.Bool ctrl
    ; "shift", Json.Bool shift
    ; "alt", Json.Bool alt
    ; "meta", Json.Bool meta ]

let measurement_json (frame : Lui_elements.frame) =
  Json.Object
    [ "x", Json.Number frame.x
    ; "y", Json.Number frame.y
    ; "width", Json.Number frame.width
    ; "height", Json.Number frame.height ]

let measurements_args measurements =
  Json.Object
    [ "measurements"
    , Json.Object
        (List.map
           (fun (key, frame) -> key, measurement_json frame)
           measurements) ]

(* keyed lookup: canvas children reconcile by their stable key, so the
   position lens must follow the child across index shifts caused by
   siblings mounting or unmounting (pen strokes append and pop at the
   end, collapse toggles add and remove node subtrees) *)
let canvas_node_position_axis tree path key axis fallback =
  match at_path tree path with
  | Some (Plugin_ui.Canvas canvas) -> (
      match
        Array.find_opt
          (fun child -> match child with
            | Plugin_ui.Canvas_node positioned -> positioned.key = key
            | Plugin_ui.Canvas_path _ | Plugin_ui.Canvas_layer _ -> false)
          canvas.children
      with
      | Some (Plugin_ui.Canvas_node positioned) -> (
          match axis with `x -> positioned.x | `y -> positioned.y)
      | _ -> fallback)
  | _ -> fallback

(* The native backend has no subtree affine transform. Because the plugin
   vocabulary is closed data, canvas zoom is instead applied as geometry:
   positions, vector commands, stroke widths, text sizes and declarative
   layout metrics are scaled before layout. Text is therefore shaped and
   rasterized at the scaled font size rather than bitmap-scaled. Host
   widgets with private intrinsic metrics (plain button chrome, inputs,
   checkbox glyphs, progress bars and block embeds) cannot be reached
   through the closed vocabulary and keep their native control metrics;
   their composed text and container geometry still scale. *)
let rec scale_node zoom node =
  let open Plugin_ui in
  if zoom = 1. then node
  else
    let children nodes = Array.map (scale_node zoom) nodes in
    match node with
    | Keyed keyed -> Keyed { keyed with child = scale_node zoom keyed.child }
    | Text text ->
        Text
          { text with
            style =
              { text.style with
                size = Option.map (fun size -> size *. zoom) text.style.size
              ; line_height = Option.map (fun line_height -> line_height *. zoom) text.style.line_height } }
    | Circle circle ->
        Circle
          { circle with
            diameter = scaled_px zoom circle.diameter
          ; stroke_width = circle.stroke_width *. zoom }
    | Button button -> Button { button with children = children button.children }
    | Math math ->
        Math { math with font_size = Some ((Option.value math.font_size ~default:15.) *. zoom) }
    | Navigation _ | Text_input _ | Checkbox _ | Date_picker _ | Select _ | Link _ | Divider | Progress _ | Block _ | Slider _ -> node
    | Popover popover ->
        Popover
          { popover with
            offset = popover.offset *. zoom
          ; trigger = scale_node zoom popover.trigger
          ; content = scale_node zoom popover.content }
    | Split split ->
        Split
          { split with
            sizing = scale_split_sizing zoom split.sizing
          ; gap = scaled_px zoom split.gap
          ; first = scale_node zoom split.first
          ; second = scale_node zoom split.second }
    | Rich_text rich ->
        Rich_text
          { runs =
              Array.map
                (function
                  | Inline_image image ->
                      Inline_image
                        { image with
                          width = Option.map (scaled_px zoom) image.width
                        ; height = Option.map (scaled_px zoom) image.height }
                  | run -> run)
                rich.runs }
    | Drop_target target -> Drop_target { target with target_child = scale_node zoom target.target_child }
    | Drag_source source -> Drag_source { source with source_child = scale_node zoom source.source_child }
    | Image image ->
        let scaled = Option.map (scaled_px zoom) in
        Image
          { image with
            width = scaled image.width
          ; height = scaled image.height
          ; min_width = scaled image.min_width
          ; min_height = scaled image.min_height
          ; max_width = scaled image.max_width
          ; max_height = scaled image.max_height }
    | Media media ->
        let scaled = Option.map (scaled_px zoom) in
        Media { media with width = scaled media.width; height = scaled media.height }
    | Column column ->
        let scaled = Option.map (scaled_px zoom) in
        Column
          { column with
            gap = scaled_px zoom column.gap
          ; padding = scaled_px zoom column.padding
          ; padding_horizontal = scaled column.padding_horizontal
          ; padding_vertical = scaled column.padding_vertical
          ; border_width = scaled_px zoom column.border_width
          ; corner_radius = scaled_px zoom column.corner_radius
          ; width = scaled column.width
          ; min_width = scaled column.min_width
          ; max_width = scaled column.max_width
          ; height = scaled column.height
          ; min_height = scaled column.min_height
          ; max_height = scaled column.max_height
          ; flex_basis = scaled column.flex_basis
          ; children = children column.children }
    | Row row ->
        let scaled = Option.map (scaled_px zoom) in
        Row
          { row with
            gap = scaled_px zoom row.gap
          ; padding = scaled_px zoom row.padding
          ; padding_horizontal = scaled row.padding_horizontal
          ; padding_vertical = scaled row.padding_vertical
          ; border_width = scaled_px zoom row.border_width
          ; corner_radius = scaled_px zoom row.corner_radius
          ; width = scaled row.width
          ; min_width = scaled row.min_width
          ; max_width = scaled row.max_width
          ; height = scaled row.height
          ; min_height = scaled row.min_height
          ; max_height = scaled row.max_height
          ; flex_basis = scaled row.flex_basis
          ; children = children row.children }
    | Grid grid ->
        let scaled = Option.map (scaled_px zoom) in
        Grid
          { grid with
            gap = scaled_px zoom grid.gap
          ; padding = scaled_px zoom grid.padding
          ; min_width = scaled grid.min_width
          ; min_height = scaled grid.min_height
          ; children = children grid.children }
    | Overlay overlay -> Overlay { overlay with children = children overlay.children }
    | Aligned aligned -> Aligned { aligned with child = scale_node zoom aligned.child }
    | Hoverable hoverable -> Hoverable { hoverable with child = scale_node zoom hoverable.child }
    | Scroll scroll -> Scroll { scroll with child = scale_node zoom scroll.child }
    | Spacer { size = Px n } -> Spacer { size = Px (scaled_px zoom n) }
    | Spacer _ -> node
    | Canvas _ -> node

let flex_fill filled =
  if filled then (Some 1., Some 0, Some 0) else (None, None, None)

let resolve_flex_fill ~has_canvas ~grow ~min_width ~min_height =
  let fallback_grow, fallback_min_width, fallback_min_height = flex_fill has_canvas in
  let pick explicit fallback = match explicit with Some _ -> explicit | None -> fallback in
  ( pick grow fallback_grow
  , pick min_width fallback_min_width
  , pick min_height fallback_min_height )

let plugin_panel_shadow = "0 10px 15px -3px rgb(0 0 0 / 0.1), 0 4px 6px -4px rgb(0 0 0 / 0.1)"

let optional_positive n = if n > 0 then Some n else None

type container_interaction = {
  hover_background : Plugin_ui.color option;
  hover_border_color : Plugin_ui.color option;
  hover_opacity : float option;
  pressed_background : Plugin_ui.color option;
  pressed_opacity : float option;
  cursor : Plugin_ui.container_cursor option;
}

let container_static_props ~shadow ~width_viewport ~height_viewport =
  let add opt prop acc =
    match opt with
    | None -> acc
    | Some value -> prop value :: acc
  in
  []
  |> add height_viewport Ui_components.Prop.height_viewport
  |> add width_viewport Ui_components.Prop.width_viewport
  |> fun acc -> if shadow then Ui_components.Prop.shadow plugin_panel_shadow :: acc else acc

let container_interaction_props (style : container_interaction) =
  let add opt prop acc =
    match opt with
    | None -> acc
    | Some value -> prop value :: acc
  in
  []
  |> add style.cursor Ui_components.Prop.cursor
  |> add style.pressed_opacity Ui_components.Prop.pressed_opacity
  |> add (resolved_color_opt style.pressed_background) Ui_components.Prop.pressed_background
  |> add style.hover_opacity Ui_components.Prop.hover_opacity
  |> add (resolved_color_opt style.hover_border_color) Ui_components.Prop.hover_border
  |> add (resolved_color_opt style.hover_background) Ui_components.Prop.hover_background

let with_static_container_props ~shadow ~width_viewport ~height_viewport elem =
  match container_static_props ~shadow ~width_viewport ~height_viewport with
  | [] -> elem
  | props -> Ui_components.with_props props elem

let with_container_props ~shadow ~width_viewport ~height_viewport
    ~hover_background ~hover_border_color ~hover_opacity
    ~pressed_background ~pressed_opacity ~cursor elem =
  let interaction =
    { hover_background; hover_border_color; hover_opacity
    ; pressed_background; pressed_opacity; cursor }
  in
  match
    container_static_props ~shadow ~width_viewport ~height_viewport
    @ container_interaction_props interaction
  with
  | [] -> elem
  | props -> Ui_components.with_props props elem

let sync_optional_prop ctx node prop encode value =
  match value with
  | Some v -> Ui_components.Prop.set ctx node (encode v)
  | None -> Lui_runtime.remove_prop ctx.Lui_ui.ui_application node prop

let apply_container_interaction ctx node (style : container_interaction) =
  let open Lui_protocol in
  sync_optional_prop ctx node HoverBackground Ui_components.Prop.hover_background (resolved_color_opt style.hover_background);
  sync_optional_prop ctx node HoverBorder Ui_components.Prop.hover_border (resolved_color_opt style.hover_border_color);
  sync_optional_prop ctx node HoverOpacity Ui_components.Prop.hover_opacity style.hover_opacity;
  sync_optional_prop ctx node PressedBackground Ui_components.Prop.pressed_background (resolved_color_opt style.pressed_background);
  sync_optional_prop ctx node PressedOpacity Ui_components.Prop.pressed_opacity style.pressed_opacity;
  sync_optional_prop ctx node Cursor Ui_components.Prop.cursor style.cursor

(* Bind optional interaction-state props reactively on the mounted container
   so hover/pressed/cursor changes update in place (and clear via RemoveProp
   when absent) without changing the structural fingerprint or remounting
   focused descendant controls. *)
let with_container_interaction_signal ~extract tree_s elem =
  Lui_elements.custom (fun ctx parent ->
    let node = Lui_elements.mount ctx ?parent elem in
    ignore (Ui_parts.standard_kind ctx node);
    let last = ref None in
    ignore
      (Signal.own ctx.Lui_ui.ui_scope
         (Signal.observe tree_s (fun tree ->
            let next = extract tree in
            if !last <> Some next then begin
              last := Some next;
              ctx.Lui_ui.ui_protect (fun () ->
                if Lui_runtime.node_live ctx.Lui_ui.ui_application node then
                  apply_container_interaction ctx node next)
            end)));
    node)

(* Child content, including fractions and session rows, determines the
   height of composite buttons independently of the compact control size. *)
let content_sized_button children elem =
  if Array.length children > 0 then
    Ui_components.with_props
      [ Ui_components.Prop.height_auto; Ui_components.Prop.padding 0 ]
      elem
  else elem


let render_button ?(sidebar = false) ?navigate ?autofocus ~label ~variant ~icon ~on_press children =
  let text = if children = [] && icon = None then label else "" in
  let icon = Option.map (fun name -> `app name) icon in
  let tooltip = if children = [] && Option.is_some icon then Some label else None in
  let on_navigate = Option.map (fun send -> function
    | Previous -> send "ArrowUp"
    | Next -> send "ArrowDown"
    | Key {key; _} -> send key) navigate in
  let standard variant =
    Ui_components.button ?autofocus ?on_navigate ~text ~label ~variant ~size:`sm ?icon ?tooltip ~text_alignment:`center
      ?padding:(if children = [] then None else Some 0) ~on_press children in
  match variant with
  | Plugin_ui.Toned tone -> Ui_components.toned_button ~tone ~text ~label ?icon ?tooltip ~on_press children
  | Default -> standard (if sidebar then `ghost else `default)
  | Primary -> standard `primary
  | Secondary -> standard `secondary
  | Outline -> standard `outline
  | Ghost -> standard `ghost
  | Destructive -> standard `destructive

(* Inline rich text is rendered from host-owned runs. Page and block links
   reuse the editor's semantic attributes so the document-level navigation,
   hover and accessibility paths behave exactly like ordinary outliner links. *)
let render_inline_runs render_child runs =
  let open Plugin_ui in
  let render_run index run =
    let key = "ir" ^ string_of_int index in
    match run with
    | Inline_text { text = value; bold; italic; strikethrough; background } ->
        text ~key ~value
          ?font_weight:(if bold then Some 700 else None)
          ?font_style:(if italic then Some `italic else None)
          ?text_decoration:(if strikethrough then Some "line-through" else None)
          ?background:(resolved_color_opt background)
          ?corner_radius:(if background <> None then Some 2 else None)
          []
    | Inline_link { text = label; badge; target } ->
        let label = if badge then "#" ^ label else label in
        let cls = if badge then "tag plugin-inline-link" else "page-ref plugin-inline-link" in
        (match target with
         | Inline_external url ->
             link ~key ~url ~text:label ~style_class:"external-link plugin-inline-link" []
         | Inline_page name ->
             link ~key ~url:(Runtime.nav_hash ("#/page/" ^ Ui_services.uri_encode_component name))
               ~target:`self_ ~text:label ~style_class:cls
               ~data_attrs:[ "data-ref", String.lowercase_ascii name; "tabindex", "0" ]
               ~foreground:"var(--lx-accent-11, var(--ls-link-text-color))" []
         | Inline_block uuid ->
             link ~key ~url:(Runtime.nav_hash ("#/block/" ^ uuid))
               ~target:`self_ ~text:label ~style_class:"page-ref plugin-inline-link"
               ~data_attrs:[ "data-uuid", uuid; "tabindex", "0" ]
               ~foreground:"var(--lx-accent-11, var(--ls-link-text-color))" [])
    | Inline_image { url; alt; width; height; allow_private } ->
        image ~key ~url:(image_url url) ~alt ?width ?height
          ~data_attrs:(image_policy_attrs allow_private) []
  in
  ignore render_child;
  row ~flex_wrap:`wrap ~gap:0 ~cross:`center (List.mapi render_run (Array.to_list runs))

(* Embedded media reuses the host's asset media player through a per-platform
   entry point: native hosts mount the full transport (keyboard focus target,
   mute control, cleartext WebKit fallback) while web hosts receive ordinary
   controls-bearing media elements. The declarative node carries only source,
   kind and dimensions; playback remains host-owned. *)
let media_element (media : Plugin_ui.media_kind) source width height =
  let is_video = match media with Plugin_ui.Audio_media -> false | Plugin_ui.Video_media -> true in
  let width = Option.value width ~default:(if is_video then 400 else 320) in
  let height = Option.value height ~default:(if is_video then 225 else 40) in
  Asset_dom.plugin_media_element ~is_video ~source ~width ~height

let layout_number (layout : Json.t) key default =
  match layout with
  | Json.Object fields -> (
      match List.assoc_opt key fields with
      | Some (Json.Number value) when Float.is_finite value && value >= 0. -> value
      | _ -> default)
  | _ -> default

let layout_color (layout : Json.t) key default =
  match layout with
  | Json.Object fields -> (
      match List.assoc_opt key fields with
      | Some (Json.String value) -> value
      | _ -> default)
  | _ -> default

let int_layout layout key default = int_of_float (layout_number layout key (float_of_int default))

(* Generic element-drag runtime. The vocabulary names only element identity,
   grouping, pointer geometry and lifecycle callbacks: plugins own the
   interaction meaning (sortable cards, resize handles, palette drops, ...)
   while the host owns pointer capture, activation timing and hit testing.
   State lives outside the view closure because plugins legitimately push a
   mirroring tree in response to drag-over edges; that reconciliation must
   not lose the active gesture. *)
type drag_gesture = {
  gesture_key : string;
  gesture_group : string;
  gesture_start_x : float;
  gesture_start_y : float;
  mutable gesture_x : float;
  mutable gesture_y : float;
  gesture_tolerance : int;
  mutable gesture_active : bool;
  mutable gesture_target : string option;
  mutable gesture_timer : int option;
}

type drag_runtime = {
  mutable drag_gesture_state : drag_gesture option;
}

let drag_runtimes : (string, drag_runtime) Hashtbl.t = Hashtbl.create 8

let drag_runtime group =
  match Hashtbl.find_opt drag_runtimes group with
  | Some runtime -> runtime
  | None ->
      let runtime = { drag_gesture_state = None } in
      if Hashtbl.length drag_runtimes >= 64 then Hashtbl.reset drag_runtimes;
      Hashtbl.replace drag_runtimes group runtime;
      runtime

(* Hit testing is purely live-DOM based — no tree-derived target registry.
     A registry snapshot rebuilt at surface render time cannot stay correct:
     keyed canvas children mount without re-rendering the surface root, and
     surfaces sharing one drag group would clobber each other's entries.
     The rendered DOM is the ground truth — an element carrying the drop
     attributes exists and is therefore a valid target, across surfaces and
     regardless of how or when it was mounted. *)
let drag_hit expected_group x y =
  match Ui_services.dom_element_at x y with
  | None -> None
  | Some element -> (
      match element.Ui_services.closest "[data-plugin-drop-key]" with
      | None -> None
      | Some target ->
          let key = target.Ui_services.attr "data-plugin-drop-key"
          and group = target.Ui_services.attr "data-plugin-drop-group" in
          let x', y', width, height = target.Ui_services.rect () in
          (match key, group with
           | Some key, Some group when group = expected_group ->
               Some (key, Lui_elements.{ x = x'; y = y'; width; height })
           | _ -> None))

let drag_event_args group key x y hit =
  Json.Object
    [ "key", Json.String key
    ; "group", Json.String group
    ; "x", Json.Number x
    ; "y", Json.Number y
    ; "targetKey", (match hit with Some (target, _) -> Json.String target | None -> Json.Null)
    ; "targetX", (match hit with Some (_, frame) -> Json.Number (x -. frame.Lui_elements.x) | None -> Json.Null)
    ; "targetY", (match hit with Some (_, frame) -> Json.Number (y -. frame.Lui_elements.y) | None -> Json.Null)
    ; "targetWidth", (match hit with Some (_, frame) -> Json.Number frame.width | None -> Json.Null)
    ; "targetHeight", (match hit with Some (_, frame) -> Json.Number frame.height | None -> Json.Null) ]

let clear_drag_timer gesture =
  match gesture.gesture_timer with
  | Some timer ->
      Ui_services.timers_clear_timeout timer;
      gesture.gesture_timer <- None
  | None -> ()

let finish_drag_gesture runtime gesture =
  clear_drag_timer gesture;
  if runtime.drag_gesture_state == Some gesture then runtime.drag_gesture_state <- None
  else runtime.drag_gesture_state <- None

let string_contains haystack needle =
  let haystack_length = String.length haystack and needle_length = String.length needle in
  let rec scan index =
    index + needle_length <= haystack_length
    && (String.sub haystack index needle_length = needle || scan (index + 1))
  in
  needle_length = 0 || scan 0

let render_drag_source ?resolve_slots dispatch render_child (source : Plugin_ui.drag_source) =
  let open Plugin_ui in
  let runtime = drag_runtime source.source_group in
  let current_source () =
    match resolve_slots with
    | Some lookup -> (match lookup () with Some current -> current | None -> source)
    | None -> source
  in
  let fire extract x y =
    match extract (current_source ()) with
    | None -> ()
    | Some slot ->
        let hit = drag_hit source.source_group x y in
        dispatch ~slot ~args:(drag_event_args source.source_group source.source_key x y hit)
  in
  let activate gesture =
    match runtime.drag_gesture_state with
    | Some current when current == gesture && not current.gesture_active ->
        current.gesture_active <- true;
        current.gesture_target <- None;
        fire (fun current -> current.on_drag_start) current.gesture_x current.gesture_y
    | _ -> ()
  in
  let start (detail : Lui_protocol.pointer_detail) =
    if detail.Lui_protocol.button = 0 && not (string_contains detail.target_class "plugin-inline-link") then begin
      (match runtime.drag_gesture_state with
       | Some previous -> finish_drag_gesture runtime previous
       | None -> ());
      let gesture =
        { gesture_key = source.source_key
        ; gesture_group = source.source_group
        ; gesture_start_x = detail.x
        ; gesture_start_y = detail.y
        ; gesture_x = detail.x
        ; gesture_y = detail.y
        ; gesture_tolerance = source.activation_tolerance_px
        ; gesture_active = false
        ; gesture_target = None
        ; gesture_timer = None }
      in
      runtime.drag_gesture_state <- Some gesture;
      let timer =
        Ui_services.timers_timeout
          (fun () ->
            gesture.gesture_timer <- None;
            activate gesture)
          source.activation_delay_ms
      in
      gesture.gesture_timer <- Some timer
    end
  in
  let move (detail : Lui_protocol.pointer_detail) =
    match runtime.drag_gesture_state with
    | Some gesture when gesture.gesture_key = source.source_key ->
        gesture.gesture_x <- detail.x;
        gesture.gesture_y <- detail.y;
        if gesture.gesture_active then begin
          let hit = drag_hit source.source_group detail.x detail.y in
          let target = Option.map fst hit in
          (* Drag-over is a coordinate-bearing input event, not a semantic
             plugin decision: emit it for movement as well as target-edge
             changes. Plugins quantize those coordinates into their own
             before/after/reorder semantics and may ignore redundant events. *)
          gesture.gesture_target <- target;
          fire (fun current -> current.on_drag_over) detail.x detail.y
        end else begin
          let dx = detail.x -. gesture.gesture_start_x in
          let dy = detail.y -. gesture.gesture_start_y in
          let distance = Float.sqrt ((dx *. dx) +. (dy *. dy)) in
          if distance > float_of_int gesture.gesture_tolerance then begin
            (* During the activation delay, tolerance is an abort threshold:
               a deliberate large movement before the delay means this was not
               a held drag activation. *)
            finish_drag_gesture runtime gesture
          end
        end
    | _ -> ()
  in
  let finish (detail : Lui_protocol.pointer_detail) cancelled =
    match runtime.drag_gesture_state with
    | Some gesture when gesture.gesture_key = source.source_key ->
        if gesture.gesture_active then begin
          if cancelled then fire (fun current -> current.on_drag_cancel) detail.x detail.y
          else
            match drag_hit source.source_group detail.x detail.y with
            | Some _ -> fire (fun current -> current.on_drop) detail.x detail.y
            | None -> fire (fun current -> current.on_drag_cancel) detail.x detail.y
        end;
        finish_drag_gesture runtime gesture
    | _ -> ()
  in
  box ~key:("plugin-drag-" ^ source.source_group ^ "-" ^ source.source_key)
    ~pointer_capture:true
    ~data_attrs:[ "data-keep-selection", "" ]
    ~on_pointer_down:start ~on_pointer_move:move
    ~on_pointer_up:(fun detail -> finish detail false)
    ~on_pointer_cancel:(fun detail -> finish detail true)
    [ render_child source.source_child ]

let render_drop_target render_child (target : Plugin_ui.drag_target) =
  let open Plugin_ui in
  box ~key:("plugin-drop-" ^ target.target_group ^ "-" ^ target.target_key)
    ~data_attrs:
      [ "data-plugin-drop-key", target.target_key
      ; "data-plugin-drop-group", target.target_group ]
    [ render_child target.target_child ]

(* A sidebar filter can change its result list on every keystroke. Keep
   each container mounted and reconcile its children independently. *)
let sidebar_fingerprint (node : Plugin_ui.node) =
  let inner = Plugin_ui.unwrap_keyed node in
  let shape = match inner with
    | Column c -> Plugin_ui.Column {c with children = [||]}
    | Row r -> Row {r with children = [||]}
    | Grid g -> Grid {g with children = [||]}
    | Scroll s -> Scroll {s with child = Divider}
    | other -> other in
  (if subtree_has_canvas node then "1" else "0")
  ^ fingerprint_string shape

let render_input ~multiline ~search ~text_signal ~placeholder ?placeholder_signal ~on_input ?on_submit () =
  if search then
    Ui_navigation.search ~text_signal ~placeholder ?placeholder_signal ~on_input ?on_submit
      ~clear_label:(I18n.t "view/clear-search") ()
  else if multiline then
    Ui_components.textarea ~min_height:36 ~max_height:116 ~padding:8
      ~text_signal ~placeholder ?placeholder_signal ~on_input
      ~submit_on_enter:(Option.is_some on_submit) ~submit_on_blur:false ?on_submit []
  else Ui_components.input ~text_signal ~placeholder ?placeholder_signal ~on_input ?on_submit []

let render_navigation ?(sidebar = false) dispatch nav =
  let current () = Signal.get nav in
  let initial : Plugin_ui.navigation = current () in
  let action slot id = dispatch ~slot ~args:(json_string "id" id) in
  let on_select id = action (current ()).on_select id in
  let on_close = Option.map (fun _ id ->
    Option.iter (fun slot -> action slot id) (current ()).on_close) initial.on_close in
  let on_reorder = Option.map (fun _ id target ->
    Option.iter (fun slot -> dispatch ~slot ~args:(Json.Object
      ["id", Json.String id; "targetId", Json.String target])) (current ()).on_reorder)
      initial.on_reorder in
  let on_action index =
    Option.iter (fun action -> dispatch ~slot:action.Plugin_ui.action_slot ~args:Json.Null)
      (List.nth_opt (current ()).heading_actions index) in
  Ui_navigation.view ~sidebar ~nav ~on_select ?on_close ?on_reorder ~on_action
    ~close_label:(I18n.t "ui/close-tab") ()

let date_picker_pick_payload ~include_time (picked : Ui_components.calendar_value) =
  let day_int = (picked.year * 10000) + (picked.month * 100) + picked.day in
  let iso =
    if include_time then
      Printf.sprintf "%04d-%02d-%02dT%02d:%02d"
        picked.year picked.month picked.day picked.hours picked.minutes
    else
      Printf.sprintf "%04d-%02d-%02d" picked.year picked.month picked.day
  in
  let base =
    [ "date", Json.String iso
    ; "year", Json.Number (float_of_int picked.year)
    ; "month", Json.Number (float_of_int picked.month)
    ; "day", Json.Number (float_of_int picked.day)
    ; "dayInt", Json.Number (float_of_int day_int) ]
  in
  let payload =
    if include_time then
      base
      @ [ "hour", Json.Number (float_of_int picked.hours)
        ; "minute", Json.Number (float_of_int picked.minutes) ]
    else base
  in
  iso, Json.Object payload

let render_date_picker ~value ~include_time ~on_pick ~on_clear =
  let initial =
    Option.bind value (fun s ->
      Option.map
        (fun (year, month, day, hours, minutes) ->
          { Ui_components.year; month; day; hours; minutes })
        (Plugin_ui.parse_date_picker_value ~include_time s))
  in
  Ui_components.civil_calendar
    ~week_starts_on:(Sdk_config.calendar_week_starts_on ())
    ~month_label:I18n.calendar_month_label
    ~day_label:I18n.calendar_day_label
    ~translate:I18n.t
    ?initial
    ~datetime:include_time
    ~min_year:Plugin_ui.min_date_picker_year
    ~max_year:Plugin_ui.max_date_picker_year
    ?on_clear
    ~on_pick:(fun picked ->
      let iso, args = date_picker_pick_payload ~include_time picked in
      if Plugin_ui.valid_date_picker_value ~include_time iso then
        on_pick iso args)
    ()

let rec render_node_in scope_path ~zoom ?navigation_deadline ?(sidebar = false) dispatch tree_s path node =
  let open Plugin_ui in
  let recurse ?(zoom = zoom) child_path child =
    render_node_in scope_path ~zoom ?navigation_deadline ~sidebar dispatch tree_s child_path child
  in
  let render_node = render_node_in scope_path in
  let render_sidebar_children () =
    let items tree = match Plugin_ui.unwrap_keyed tree with
      | Column c -> c.children
      | Row r -> r.children
      | Grid g -> g.children
      | Scroll s -> [|s.child|]
      | _ -> invalid_arg "Expected a sidebar container" in
    [keyed ~source:(reactive (fun tree -> Array.to_list
          (Array.mapi (fun i child -> (i, sidebar_fingerprint child), child) (items tree))) tree_s)
       ~key:fst ~cmp:compare ~mount:(fun entry ->
         scoped (fun context ->
           let child = Logseq_el.own context (Signal.map snd entry) in
           render_node ~zoom ?navigation_deadline ~sidebar:true dispatch child [] (Signal.get child)))]
  in
  let render_container_children container_kind initial_children =
    let items_of current_children =
      Array.to_list
        (Array.mapi
           (fun index child ->
             let segment =
               match Plugin_ui.node_key child with
               | Some key -> Node_key key
               | None -> Child_index index
             in
             (segment, child))
           current_children)
    in
    let last_items = ref (items_of initial_children) in
    [keyed
       ~source:(reactive
         (fun tree ->
           match at_path tree path, container_kind with
           | Some (Column column), `Column ->
               let items = items_of column.children in
               last_items := items;
               items
           | Some (Row row), `Row ->
               let items = items_of row.children in
               last_items := items;
               items
           | Some (Grid grid), `Grid ->
               let items = items_of grid.children in
               last_items := items;
               items
           | _ -> !last_items)
         tree_s)
       ~key:(fun (segment, child) -> (segment, fingerprint_string child))
       ~cmp:(fun (seg_a, fp_a) (seg_b, fp_b) ->
         match compare_path_segment seg_a seg_b with
         | 0 -> String.compare fp_a fp_b
         | order -> order)
       ~mount:(fun entry ->
         scoped (fun context ->
           let segment, child = Signal.get entry in
           let child_s = Logseq_el.own context (Signal.map snd entry) in
           render_node_in (scope_path @ path @ [segment]) ~zoom ?navigation_deadline
             ~sidebar dispatch child_s [] (scale_node zoom child)))]
  in
  let render_scroll_child child =
    if sidebar && path = [] then
      render_sidebar_children ()
    else
      [render_node ~zoom ?navigation_deadline ~sidebar dispatch tree_s (path @ [Child_index 0]) child]
  in
  let fire extract args =
    match slot_at (Signal.get tree_s) path extract with
    | Some slot -> dispatch ~slot ~args
    | None -> () in
  match node with
  | Keyed { child; _ } ->
      render_node ~zoom ?navigation_deadline ~sidebar dispatch tree_s path child
  | Text { content; style } ->
      let font_size = Option.map (fun n -> Printf.sprintf "%.6gpx" n) style.size in
      let line_height = Option.map (fun n -> Printf.sprintf "%.6gpx" n) style.line_height in
      let font_family = if style.mono then Some "monospace" else None in
      let text_decoration = if style.strikethrough then Some "line-through" else None in
      let text_overflow = if style.ellipsis then Some `ellipsis else None in
      let overflow = if style.ellipsis then Some `hidden else None in
      text
        ~value:(reactive (fun tree -> match at_path tree path with
          | Some (Text text) -> text.content | _ -> content) tree_s)
        ?font_size ?font_weight:style.weight ?line_height ?foreground:(resolved_color_opt style.color) ?font_family
        ?text_alignment:(text_align_of style.align)
        ?text_decoration ?white_space:(white_space_of style.white_space)
        ?line_clamp:style.max_lines ?text_overflow ?overflow
        []
  | Navigation initial ->
      scoped (fun ctx ->
        let nav = Logseq_el.own ctx (Signal.map (fun tree ->
          match at_path tree path with
          | Some (Navigation nav) -> nav
          | _ -> initial) tree_s) in
        render_navigation ~sidebar dispatch nav)
  | Button { label; variant; icon; children; on_navigate; navigation_target; _ } ->
      (* Only a recent keyboard event in this mounted pane can move focus.
         Consume it once, even if several buttons nominate themselves. *)
      let autofocus = match navigation_deadline with
        | Some deadline when navigation_target && Option.is_some on_navigate
                             && Ui_services.time_now () < !deadline ->
            deadline := 0.;
            Some true
        | _ -> None in
      let navigate = Option.map (fun _ key ->
        Option.iter (fun deadline -> deadline := Ui_services.time_now () +. 250.) navigation_deadline;
        fire (function Button button -> button.on_navigate | _ -> None) (json_string "key" key)) on_navigate in
      let render label =
        let current_children =
          match at_path (Signal.get tree_s) path with
          | Some (Button button) -> Array.map (scale_node zoom) button.children
          | _ -> children
        in
        content_sized_button current_children
          (render_button ~sidebar ?navigate ?autofocus ~label ~variant ~icon
            ~on_press:(fun () ->
              fire (function Button button -> Some button.on_press | _ -> None) Json.Null)
            (List.mapi (fun index child -> recurse (path @ [Child_index index]) child)
               (Array.to_list children))) in
      scoped (fun ctx ->
        let current = Logseq_el.own ctx (Signal.map (fun tree ->
          match at_path tree path with Some (Button b) -> b.label | _ -> label) tree_s) in
        reactive ~equal:String.equal render current)
  | Text_input { search; multiline; value; placeholder; on_submit; _ } ->
      let pending_echoes = ref [] in
      let local_value = ref value in
      let last_authoritative = ref value in
      let reconciled_text tree =
        let authoritative =
          match at_path tree path with
          | Some (Text_input input) -> input.value
          | _ -> value
        in
        if authoritative <> !last_authoritative then begin
          last_authoritative := authoritative;
          match keep_newer_input_echo authoritative !pending_echoes with
          | Some newer -> pending_echoes := newer
          | None ->
              (* A value outside the echo sequence is an authoritative
                 plugin reset/transformation and must win immediately. *)
              pending_echoes := [];
              local_value := authoritative
        end;
        if !pending_echoes = [] then authoritative else !local_value
      in
      scoped (fun ctx ->
        let text_signal = Logseq_el.own ctx (Signal.map reconciled_text tree_s) in
        let placeholder_signal = Logseq_el.own ctx (Signal.map (fun tree ->
          match at_path tree path with
          | Some (Text_input input) -> input.placeholder | _ -> placeholder) tree_s) in
        render_input ~multiline ~search ~text_signal ~placeholder ~placeholder_signal
        ~on_input:(fun value ->
          local_value := value;
          pending_echoes := value :: !pending_echoes;
          fire (function Text_input input -> Some input.on_change | _ -> None)
            (json_string "value" value))
        ?on_submit:(match on_submit with
          | Some _ ->
              Some (fun () ->
                fire (function Text_input input -> input.on_submit | _ -> None) Json.Null)
          | None -> None)
        ())
  | Checkbox { checked; label; _ } ->
      Ui_components.checkbox
        ~label
        ~checked:(reactive (fun tree -> match at_path tree path with
          | Some (Checkbox checkbox) -> checkbox.checked | _ -> checked) tree_s)
        ~on_toggle:(fun checked ->
          fire (function Checkbox checkbox -> Some checkbox.on_toggle | _ -> None)
            (json_bool "checked" checked))
        []
  | Date_picker { value; include_time; on_clear; _ } ->
      let pending_picks = ref [] in
      let mounted_value = ref value in
      let last_authoritative = ref value in
      let mount_version = ref 0 in
      let rec take n = function
        | [] -> []
        | _ when n <= 0 -> []
        | head :: tail -> head :: take (n - 1) tail
      in
      let mount_state tree =
        let authoritative =
          match at_path tree path with
          | Some (Date_picker picker) -> picker.value
          | _ -> value
        in
        if authoritative <> !last_authoritative then begin
          last_authoritative := authoritative;
          match authoritative with
          | Some picked -> (
              match keep_newer_input_echo picked !pending_picks with
              | Some newer ->
                  pending_picks := newer;
                  mounted_value := authoritative
              | None ->
                  pending_picks := [];
                  mounted_value := authoritative;
                  incr mount_version)
          | None ->
              pending_picks := [];
              mounted_value := None;
              incr mount_version
        end;
        !mount_version, !mounted_value
      in
      let render_calendar (_, current_value) =
        render_date_picker
          ~value:current_value
          ~include_time
          ~on_pick:(fun iso args ->
            pending_picks := iso :: take 7 !pending_picks;
            fire (function Date_picker picker -> Some picker.on_pick | _ -> None) args)
          ~on_clear:(Option.map
            (fun _ () ->
              pending_picks := [];
              fire (function Date_picker picker -> picker.on_clear | _ -> None) Json.Null)
            on_clear)
      in
      scoped (fun ctx ->
        let state = Logseq_el.own ctx (Signal.map mount_state tree_s) in
        reactive ~equal:(fun (a, _) (b, _) -> a = b) render_calendar state)
  | Select { value; placeholder; label; disabled; options; _ } ->
      let path_key = String.concat "-" (List.map path_scope_segment path) in
      scoped (fun ctx ->
        let opened = Signal.state ctx.Lui_ui.ui_scheduler false in
        let disabled_s =
          Logseq_el.own ctx
            (Signal.map
               (fun tree ->
                 match at_path tree path with
                 | Some (Select current) -> current.disabled
                 | _ -> disabled)
               tree_s)
        in
        let close () = Runtime.signal_set opened false in
        ignore
          (Signal.own ctx.Lui_ui.ui_scope
             (Signal.subscribe ~emit_initial:false disabled_s (fun is_disabled ->
                if is_disabled && Runtime.signal_get opened then close ())));
        let menu_open =
          Logseq_el.own ctx
            (Signal.map2
               (fun is_open is_disabled ->
                 is_open && not is_disabled && Array.length options > 0)
               (Signal.value opened) disabled_s)
        in
        box
          [ Ui_components.select_feedback ~disabled_signal:disabled_s @@
            Ui_components.with_props
              [ Ui_components.Prop.font_size "0.875rem"
              ; Ui_components.Prop.line_height "1.25rem" ] @@
            Ui_parts.string_prop Lui_protocol.BorderColorValue
              ~value:(reactive (fun is_open ->
                if is_open then "hsl(var(--ring))" else "hsl(var(--border))") menu_open)
              (select ?label:(non_empty_label label) ~height:32 ~min_width:0
                 ~corner_radius:6 ~border_width:1
                 ~background:(reactive (fun is_open ->
                   if is_open then Ui_components.control_hover else "hsl(var(--background))") menu_open)
                 ~text:(reactive (fun tree ->
                   match at_path tree path with
                   | Some (Select current) -> select_display_text current.options current.value
                   | _ -> select_display_text options value) tree_s)
                 ~placeholder:(reactive (fun tree ->
                   match at_path tree path with
                   | Some (Select current) -> current.placeholder
                   | _ -> placeholder) tree_s)
                 ~disabled_signal:disabled_s
                 ~on_press:(fun () ->
                   if not (Signal.get disabled_s) && Array.length options > 0 then
                     Runtime.signal_set opened (not (Runtime.signal_get opened)))
                 ~on_dismiss:close
                 [])
          ; if_ ~test:menu_open
              (Ui_components.menu_card ~key:("plugin-select-menu-" ^ path_key) ~cls:"ls-select-content"
                 ~anchor:`below ~anchor_alignment:`start ~offset:4. ~max_height:280
                 ~on_dismiss:close
                 (List.mapi
                    (fun index (opt : Plugin_ui.select_option) ->
                      Ui_components.dropdown_menu_item
                        ~key:("plugin-select-opt-" ^ string_of_int index)
                        ~text:opt.opt_label
                        ?icon:(Option.map (fun name -> `app name) opt.opt_icon)
                        ~selection_placement:`leading
                        ~min_height:32
                        ~disabled:opt.opt_disabled
                        ~selected:(reactive (fun tree ->
                          match at_path tree path with
                          | Some (Select current) -> current.value = Some opt.opt_value
                          | _ -> value = Some opt.opt_value) tree_s)
                        ~on_press:(fun () ->
                          if not opt.opt_disabled then begin
                            close ();
                            fire (function Select current -> Some current.on_change | _ -> None)
                              (json_string "value" opt.opt_value)
                          end)
                        [])
                    (Array.to_list options))) ])
  | Popover { side; align; offset; trigger; content; _ } ->
      let path_key = String.concat "-" (List.map path_scope_segment path) in
      let container children =
        if subtree_has_canvas trigger then
          column ~grow:1. ~min_width:0 ~min_height:0 children
        else box children
      in
      container
        [ recurse (path @ [Child_index 0]) trigger
        ; if_
            ~test:(reactive (fun tree ->
              match at_path tree path with
              | Some (Popover current) -> current.open_
              | _ -> false) tree_s)
            (Ui_components.popover_card ~key:("plugin-popover-" ^ path_key)
               ~anchor:(popover_side_of side)
               ~anchor_alignment:(popover_align_of align)
               ~offset
               ~on_dismiss:(fun () ->
                 fire (function Popover current -> Some current.on_dismiss | _ -> None) Json.Null)
               [ keyed
                   ~source:(reactive (fun tree ->
                     match at_path tree path with
                     | Some (Popover current) ->
                         let scaled = scale_node zoom current.content in
                         [ fingerprint_string scaled, scaled ]
                     | _ -> [ fingerprint_string content, content ]) tree_s)
                   ~key:fst
                   ~cmp:String.compare
                   ~mount:(fun entry ->
                     let _, node = Signal.get entry in
                     recurse (path @ [Child_index 1]) node) ]) ]
  | Split { sizing; gap; label; first; second; on_resize } ->
      let on_resize =
        match on_resize with
        | None -> None
        | Some _ ->
            Some (fun next ->
              if Float.is_finite next then
                match at_path (Signal.get tree_s) path with
                | Some (Split current) -> (
                    match current.on_resize with
                    | None -> ()
                    | Some slot ->
                        dispatch ~slot ~args:(split_resize_args ~zoom current.sizing next))
                | _ -> ())
      in
      split ~gap ~grow:1. ~min_width:0 ~min_height:0 ?label:(non_empty_label label)
        ~sizing:(reactive (fun tree ->
          match at_path tree path with
          | Some (Split current) -> lui_split_sizing (scale_split_sizing zoom current.sizing)
          | _ -> lui_split_sizing sizing) tree_s)
        ?on_resize
        (recurse (path @ [Child_index 0]) first)
        (recurse (path @ [Child_index 1]) second)
  | Link { label; url_target } when sidebar ->
      Ui_components.with_props [Ui_components.Prop.font_size "0.8125rem";
        Ui_components.Prop.hover_background Ui_navigation.hover;
        Ui_components.Prop.focus_shadow Ui_navigation.focus]
        (link ~url:url_target ~text:label ~foreground:Ui_navigation.text_color
           ~padding_horizontal:9 ~height:32 ~corner_radius:8 ~margin_top:8 [])
  | Link { label; url_target } -> link ~url:url_target ~text:label []
  | Image { image_source; image_allow_private; alt; width; height; min_width; min_height; max_width; max_height } ->
      image ~url:(image_url image_source) ~alt ?width ?height ?min_width ?min_height ?max_width ?max_height
        ~data_attrs:(image_policy_attrs image_allow_private) []
  | Media { media_kind; media_source; width; height; _ } ->
      media_element media_kind media_source width height
  | Math { tex; display; color; font_size } -> Logseq_katex.el ~block:false ~display ~tex ?color ?font_size ()
  | Circle { diameter; fill; stroke; stroke_width } ->
      circle_element diameter fill stroke stroke_width
  | Slider { value; label; _ } ->
      slider
        ~width:120
        ~height:20
        ~value:(reactive (fun tree -> match at_path tree path with
          | Some (Slider slider) -> slider.value | _ -> value) tree_s)
        ~label
        ~on_change:(fun next ->
          fire (function Slider slider -> Some slider.on_change | _ -> None)
            (Json.Object ["value", Json.Number next]))
        []
  | Overlay { alignment; children } ->
      let grow, min_width, min_height = flex_fill (Array.exists subtree_has_canvas children) in
      overlay ~alignment:(overlay_align_of alignment) ?grow ?min_width ?min_height
        (List.mapi
           (fun index child ->
             let rendered = recurse (path @ [Child_index index]) child in
             if index = 0 then rendered
             else
               match Plugin_ui.unwrap_keyed child with
               | Aligned aligned -> align (overlay_align_of aligned.alignment) rendered
               | _ -> rendered)
           (Array.to_list children))
  | Aligned { child; _ } ->
      recurse (path @ [Child_index 0]) child
  | Hoverable { child; opacity; _ } ->
      box
        ~opacity:(reactive (fun tree -> match at_path tree path with
          | Some (Hoverable hoverable) -> hoverable.opacity | _ -> opacity) tree_s)
        ~on_pointer_enter:(fun () ->
          fire (function Hoverable hoverable -> Some hoverable.on_hover | _ -> None)
            (json_bool "hovered" true))
        ~on_pointer_leave:(fun () ->
          fire (function Hoverable hoverable -> Some hoverable.on_hover | _ -> None)
            (json_bool "hovered" false))
        [recurse (path @ [Child_index 0]) child]
  | Column { layout; gap; padding; padding_horizontal; padding_vertical; main; cross; background; border_color; border_width; corner_radius; shadow; hover_background; hover_border_color; hover_opacity; pressed_background; pressed_opacity; cursor; width; min_width; max_width; height; min_height; max_height; width_viewport; height_viewport; grow; shrink; flex_basis; on_press; on_context_menu; children } ->
      let grow, min_width, min_height =
        resolve_flex_fill ~has_canvas:(Array.exists subtree_has_canvas children) ~grow ~min_width ~min_height
      in
      let on_press_handler =
        Option.map (fun _ () ->
          fire (function Column column -> column.on_press | _ -> None) Json.Null)
          on_press
      in
      let on_context_menu_handler =
        Option.map (fun _ detail ->
          fire (function Column column -> column.on_context_menu | _ -> None)
            (context_menu_args detail))
          on_context_menu
      in
      let cursor = container_cursor on_press cursor in
      let initial =
        { hover_background; hover_border_color; hover_opacity
        ; pressed_background; pressed_opacity; cursor }
      in
      let extract tree =
        match at_path tree path with
        | Some (Column c) ->
            { hover_background = c.hover_background
            ; hover_border_color = c.hover_border_color
            ; hover_opacity = c.hover_opacity
            ; pressed_background = c.pressed_background
            ; pressed_opacity = c.pressed_opacity
            ; cursor = container_cursor c.on_press c.cursor }
        | _ -> initial
      in
      with_container_interaction_signal ~extract tree_s
        (with_static_container_props ~shadow ~width_viewport ~height_viewport
           (column ?data_attrs:(container_data_attrs ?layout ~pressable:(Option.is_some on_press) ()) ~gap ~padding ?padding_horizontal ?padding_vertical ?main:(main_align_of main) ?cross:(cross_align_of cross) ?background:(resolved_color_opt background) ?border_color:(resolved_color_opt border_color)
              ?border_width:(optional_positive border_width) ?corner_radius:(optional_positive corner_radius)
              ?width ?min_width ?max_width ?height ?min_height ?max_height ?grow ?shrink ?flex_basis
              ?on_press:on_press_handler ?on_context_menu:on_context_menu_handler
              (render_container_children `Column children)))
  | Row { gap; padding; padding_horizontal; padding_vertical; main; cross; background; border_color; border_width; corner_radius; shadow; hover_background; hover_border_color; hover_opacity; pressed_background; pressed_opacity; cursor; width; min_width; max_width; height; min_height; max_height; width_viewport; height_viewport; grow; shrink; flex_basis; flex_wrap; on_press; on_context_menu; children } ->
      let grow, min_width, min_height =
        resolve_flex_fill ~has_canvas:(Array.exists subtree_has_canvas children) ~grow ~min_width ~min_height
      in
      let on_press_handler =
        Option.map (fun _ () ->
          fire (function Row row -> row.on_press | _ -> None) Json.Null)
          on_press
      in
      let on_context_menu_handler =
        Option.map (fun _ detail ->
          fire (function Row row -> row.on_context_menu | _ -> None)
            (context_menu_args detail))
          on_context_menu
      in
      let cursor = container_cursor on_press cursor in
      let initial =
        { hover_background; hover_border_color; hover_opacity
        ; pressed_background; pressed_opacity; cursor }
      in
      let extract tree =
        match at_path tree path with
        | Some (Row r) ->
            { hover_background = r.hover_background
            ; hover_border_color = r.hover_border_color
            ; hover_opacity = r.hover_opacity
            ; pressed_background = r.pressed_background
            ; pressed_opacity = r.pressed_opacity
            ; cursor = container_cursor r.on_press r.cursor }
        | _ -> initial
      in
      with_container_interaction_signal ~extract tree_s
        (with_static_container_props ~shadow ~width_viewport ~height_viewport
           (row ?data_attrs:(container_data_attrs ~pressable:(Option.is_some on_press) ()) ~gap ~padding ?padding_horizontal ?padding_vertical ?main:(main_align_of main) ?cross:(cross_align_of cross) ?background:(resolved_color_opt background) ?border_color:(resolved_color_opt border_color)
              ?border_width:(optional_positive border_width) ?corner_radius:(optional_positive corner_radius)
              ?width ?min_width ?max_width ?height ?min_height ?max_height ?grow ?shrink ?flex_basis
              ~flex_wrap:(if flex_wrap then `wrap else `nowrap)
              ?on_press:on_press_handler ?on_context_menu:on_context_menu_handler
              (render_container_children `Row children)))
  | Grid { columns; gap; padding; cross; min_width; min_height; grow; children } ->
      let grow, min_width, min_height =
        resolve_flex_fill ~has_canvas:(Array.exists subtree_has_canvas children) ~grow ~min_width ~min_height
      in
      grid ~columns ~gap ~padding ?cross:(cross_align_of cross) ?grow ?min_width ?min_height
        (render_container_children `Grid children)
  | Scroll { child; viewport = Some (anchor, token); _ } ->
      (* Keep both viewport and sibling inputs mounted as messages arrive.
         Only a new token resets a reader's scroll position. *)
      let current tree =
        match at_path tree path with
        | Some (Scroll { child; viewport = Some (_, token); _ }) -> token, child
        | _ -> token, child in
      scoped (fun ctx ->
        let state = Logseq_el.own ctx (Signal.map current tree_s) in
        let version = Logseq_el.own ctx (Signal.map fst state) in
        let content = Logseq_el.own ctx (Signal.map snd state) in
        reactive (fun token ->
          list ~key:("viewport-" ^ string_of_int token) ~scroll_end_pin:(anchor = `End) ~grow:1. ~min_height:0
            [reactive ~equal:(fun a b -> fingerprint_string a = fingerprint_string b)
               (fun node ->
                 render_node ~zoom ?navigation_deadline ~sidebar dispatch content [] (scale_node zoom node))
               content]) version)
  | Scroll { child; orientation; viewport = None } ->
      let grow, min_width, min_height = flex_fill (sidebar || subtree_has_canvas child) in
      scroll ~orientation:(match orientation with Plugin_ui.Scroll_vertical -> `vertical | Plugin_ui.Scroll_horizontal -> `horizontal) ?grow ?min_width ?min_height
        (render_scroll_child child)
  | Divider -> divider []
  | Spacer { size } -> (
      match size with
      | Px n -> spacer ~width:n ~height:n []
      | Fraction f -> spacer ~grow:f []
      | Hug -> spacer [])
  | Progress { value } ->
      progress
        ~value:(reactive (fun tree -> match at_path tree path with
          | Some (Progress progress) -> progress.value | _ -> value) tree_s)
        []
  | Canvas { children; background; offset_x; offset_y; scale; pan_enabled; zoom_enabled; cursor; on_wheel; _ } ->
      Lui_elements.scoped (fun ctx ->
        let scheduler = ctx.Lui_ui.ui_scheduler in
        let viewport_st = Signal.state scheduler (offset_x, offset_y, scale) in
        let viewport_s = Signal.value viewport_st in
        let last_pointer = ref None in
        let pan_start = ref None in
        let disposed = ref false in
        Signal.on_dispose ctx.Lui_ui.ui_scope (fun () -> disposed := true);
        let measured_frames = Hashtbl.create 8 in
        let pending_frames = Hashtbl.create 8 in
        let measure_scheduled = ref false in
        let flush_measurements () =
          measure_scheduled := false;
          if (not !disposed) && Hashtbl.length pending_frames > 0 then begin
            let measurements =
              Hashtbl.fold (fun key frame acc -> (key, frame) :: acc) pending_frames []
              |> List.sort (fun (a, _) (b, _) -> String.compare a b)
            in
            Hashtbl.clear pending_frames;
            fire (function Canvas canvas -> canvas.on_measure | _ -> None)
              (measurements_args measurements)
          end
          else Hashtbl.clear pending_frames
        in
        let note_measurement key (frame : Lui_elements.frame) =
          let offset_x, offset_y, zoom = Runtime.signal_get viewport_st in
          let frame =
            { Lui_elements.x = (frame.x -. offset_x) /. zoom
            ; y = (frame.y -. offset_y) /. zoom
            ; width = frame.width /. zoom
            ; height = frame.height /. zoom }
          in
          let changed =
            match Hashtbl.find_opt measured_frames key with
            | Some previous -> previous <> frame
            | None -> true
          in
          (* Loop guard: only real frame deltas enter the batch. A plugin
             relayout that converges (same frame after re-measurement)
             therefore produces no further onMeasure event. Batches are
             flushed once through the host scheduler rather than once per
             node event. *)
          if changed then begin
            Hashtbl.replace measured_frames key frame;
            Hashtbl.replace pending_frames key frame;
            if not !measure_scheduled then begin
              measure_scheduled := true;
              (!Runtime.schedule_flush) flush_measurements
            end
          end
        in
        let fire_pointer phase detail =
          let x, y = world_point (Runtime.signal_get viewport_st) detail in
          let previous = !last_pointer in
          last_pointer := Some (x, y);
          fire (function Canvas canvas -> canvas.on_pointer | _ -> None)
            (canvas_pointer_args phase previous x y detail)
        in
        let fire_viewport () =
          fire (function Canvas canvas -> canvas.on_viewport | _ -> None)
            (viewport_args (Runtime.signal_get viewport_st))
        in
        let debounce_viewport = Ui_services.timers_debounce 80 in
        let schedule_viewport () =
          debounce_viewport (fun () ->
            if not !disposed then fire_viewport ())
        in
        let pan_dirty = ref false in
        let wheel_key =
          match on_wheel, zoom_enabled with
          | None, false -> None
          | _ ->
              (* Wheel delivery is deferred and coalescing, never direct.
                 The native host hit-test path invokes [dispatch_wheel]
                 synchronously from raw input processing, outside the
                 application entry — invoking the plugin here would touch
                 UI services without entry ownership, which is fatal on
                 native ("UI services require ownership of the application
                 entry"). Scheduling through the flush deferral instead
                 delivers the event from the host mailbox drain, which
                 only ever runs inside the entry lock — the same ownership
                 pointer and key delivery already run under.
                 Coalescing is delta-accumulating: at most one delivery is
                 pending per canvas, a high-frequency scroll burst sums
                 its deltas and keeps the latest position and modifiers.
                 Wheel is a continuous signal like graph-change edges —
                 the count of ticks carries no meaning, only how far the
                 scroll travelled — so merging can neither lose state nor
                 queue unboundedly behind the plugin's FIFO invocation
                 channel the way one invocation per tick would. *)
              let pending_wheel = ref None in
              let wheel_scheduled = ref false in
              let deliver_wheel () =
                wheel_scheduled := false;
                match !pending_wheel with
                | None -> ()
                | Some (x, y, delta_x, delta_y, ctrl, shift, alt, meta) ->
                    pending_wheel := None;
                    if not !disposed then begin
                      let world_x, world_y =
                        let offset_x, offset_y, zoom = Runtime.signal_get viewport_st in
                        ((x -. offset_x) /. zoom, (y -. offset_y) /. zoom)
                      in
                      fire (function Canvas canvas -> canvas.on_wheel | _ -> None)
                        (wheel_args ~x:world_x ~y:world_y ~delta_x ~delta_y ~ctrl ~shift ~alt ~meta)
                    end
              in
              Some
                (register_wheel_handler ctx.Lui_ui.ui_scope
                   (fun ~momentum ~x ~y ~delta_x ~delta_y ~ctrl ~shift ~alt ~meta ->
                     if zoom_enabled && not momentum && delta_y <> 0. then begin
                       let offset_x, offset_y, scale = Runtime.signal_get viewport_st in
                       let magnitude = Float.abs delta_y in
                       let units = if magnitude >= 20. then magnitude /. 100. else magnitude in
                       let scaled_units = Float.min 2. units *. Float.of_int (compare delta_y 0.) in
                       let next_scale = Float.min 32. (Float.max 0.05 (scale *. exp (scaled_units *. 0.18))) in
                       if next_scale <> scale then begin
                         let world_x = (x -. offset_x) /. scale in
                         let world_y = (y -. offset_y) /. scale in
                         Runtime.signal_set viewport_st
                           ( x -. (world_x *. next_scale)
                           , y -. (world_y *. next_scale)
                           , next_scale );
                         schedule_viewport ()
                       end
                     end;
                     (match on_wheel with
                      | Some _ ->
                          pending_wheel := Some
                            (match !pending_wheel with
                             | Some (_, _, acc_x, acc_y, _, _, _, _) ->
                                 (x, y, acc_x +. delta_x, acc_y +. delta_y, ctrl, shift, alt, meta)
                             | None -> (x, y, delta_x, delta_y, ctrl, shift, alt, meta));
                          if not !wheel_scheduled then begin
                            wheel_scheduled := true;
                            (!Runtime.schedule_flush) deliver_wheel
                          end
                      | None -> ())))
        in
        let on_pointer_down (detail : Lui_protocol.pointer_detail) =
          if pan_enabled then
            pan_start := Some (detail.x, detail.y, Runtime.signal_get viewport_st);
          fire_pointer "down" detail
        and on_pointer_move (detail : Lui_protocol.pointer_detail) =
          let x, y = world_point (Runtime.signal_get viewport_st) detail in
          let previous = !last_pointer in
          last_pointer := Some (x, y);
          let panning =
            match !pan_start with
            | Some (start_x, start_y, (start_offset_x, start_offset_y, start_scale))
              when pan_enabled && detail.target_class = "plugin-canvas" ->
                Runtime.signal_set viewport_st
                  ( start_offset_x +. (detail.x -. start_x)
                  , start_offset_y +. (detail.y -. start_y)
                  , start_scale );
                pan_dirty := true;
                schedule_viewport ();
                true
            | Some _ | None -> false
          in
          if not panning then
            fire (function Canvas canvas -> canvas.on_pointer | _ -> None)
              (canvas_pointer_args "move" previous x y detail)
        and on_pointer_up (detail : Lui_protocol.pointer_detail) =
          pan_start := None;
          let finish_pan = !pan_dirty in
          pan_dirty := false;
          fire_pointer "up" detail;
          if finish_pan then fire_viewport ()
        and on_pointer_cancel (detail : Lui_protocol.pointer_detail) =
          pan_start := None;
          last_pointer := None;
          fire_pointer "cancel" detail
        in
        (* keyed child reconciliation: the canvas element outlives its
           children. Mid-gesture pen flushes only mount or update the
           affected child — the canvas view holding the pointer capture
           is never torn down, so the up event keeps arriving and strokes
           commit. *)
        let child_items =
          Logseq_el.own ctx
            (Signal.map
               (fun tree ->
                 match at_path tree path with
                 | Some (Canvas canvas) -> Array.to_list canvas.children
                 | _ -> Array.to_list children)
               tree_s)
        in
        let zoom_s =
          let own s = Signal.own_signal ctx.Lui_ui.ui_scope s in
          own (Signal.cutoff Float.equal (own (Signal.map (fun (_, _, zoom) -> zoom) viewport_s)))
        in
        let rendered =
          [ keyed
              ~source:child_items
              ~key:canvas_child_identity
              ~cmp:(fun (key_a, fp_a) (key_b, fp_b) ->
                match String.compare key_a key_b with
                | 0 -> String.compare fp_a fp_b
                | order -> order)
              ~mount:(fun item ->
                let child = Signal.get item in
                match child with
                | Canvas_node { key; x; y; measure; child } ->
                    Lui_elements.scoped (fun child_ctx ->
                      let x_signal =
                        Logseq_el.own child_ctx
                          (Signal.map2
                             (fun tree (offset_x, _, zoom) ->
                               offset_x +. (canvas_node_position_axis tree path key `x x *. zoom))
                             tree_s viewport_s)
                      in
                      let y_signal =
                        Logseq_el.own child_ctx
                          (Signal.map2
                             (fun tree (_, offset_y, zoom) ->
                               offset_y +. (canvas_node_position_axis tree path key `y y *. zoom))
                             tree_s viewport_s)
                      in
                      let on_frame =
                        if measure then Some (note_measurement key) else None
                      in
                      positioned_canvas_node_signal ?on_frame key x_signal y_signal
                        (reactive
                           (fun child_zoom ->
                             recurse ~zoom:child_zoom (path @ [Canvas_key key]) (scale_node child_zoom child))
                           zoom_s))
                | Canvas_path { key; _ } ->
                    Lui_elements.scoped (fun child_ctx ->
                      reactive_paint_element child_ctx viewport_s zoom_s item key
                        "plugin-canvas-path" compile_canvas_path)
                | Canvas_layer { key; _ } ->
                    Lui_elements.scoped (fun child_ctx ->
                      reactive_paint_element child_ctx viewport_s zoom_s item key
                        "plugin-canvas-layer" compile_canvas_layer)) ]
        in
        let plugin_cursor = Option.map canvas_cursor_name cursor in
        match resolved_color_opt background, wheel_key with
        | Some background, Some key ->
            canvas_container ?plugin_cursor ~key ~wheel_key:key ~background ~on_pointer_down ~on_pointer_move ~on_pointer_up ~on_pointer_cancel rendered
        | Some background, None ->
            canvas_container ?plugin_cursor ~background ~on_pointer_down ~on_pointer_move ~on_pointer_up ~on_pointer_cancel rendered
        | None, Some key ->
            canvas_container ?plugin_cursor ~key ~wheel_key:key ~on_pointer_down ~on_pointer_move ~on_pointer_up ~on_pointer_cancel rendered
        | None, None -> canvas_container ?plugin_cursor ~on_pointer_down ~on_pointer_move ~on_pointer_up ~on_pointer_cancel rendered)
  | Rich_text { runs } ->
      render_inline_runs (recurse path) runs
  | Drop_target target ->
      render_drop_target (fun child -> recurse (path @ [Child_index 0]) child) target
  | Drag_source source ->
      let resolve_slots () =
        match at_path (Signal.get tree_s) path with
        | Some (Drag_source current) -> Some current
        | _ -> None
      in
      render_drag_source ~resolve_slots dispatch (fun child -> render_node ~zoom ?navigation_deadline ~sidebar dispatch tree_s (path @ [Child_index 0]) child) source
  | Block { uuid; editable } ->
      (* the embed is host state, not tree data: it survives structural
         remounts of sibling content keyed only by position in the tree *)
      block_embed (scope_path @ path) uuid editable

let render_signaled ?navigation_deadline ?(sidebar = false) dispatch tree_s path node =
  render_node_in [] ~zoom:1. ?navigation_deadline ~sidebar dispatch tree_s path node

(* static one-shot render for hosts without a signal channel *)
let render dispatch node =
  let rec static node =
    let open Plugin_ui in
    match node with
    | Keyed { child; _ } -> static child
    | Text { content; style } ->
        let font_size = Option.map (fun n -> Printf.sprintf "%.6gpx" n) style.size in
        let line_height = Option.map (fun n -> Printf.sprintf "%.6gpx" n) style.line_height in
        let font_family = if style.mono then Some "monospace" else None in
        let text_decoration = if style.strikethrough then Some "line-through" else None in
        let text_overflow = if style.ellipsis then Some `ellipsis else None in
        let overflow = if style.ellipsis then Some `hidden else None in
        text ~value:content ?font_size ?font_weight:style.weight ?line_height
          ?foreground:(resolved_color_opt style.color) ?font_family
          ?text_alignment:(text_align_of style.align)
          ?text_decoration ?white_space:(white_space_of style.white_space)
          ?line_clamp:style.max_lines ?text_overflow ?overflow []
    | Navigation nav ->
        scoped (fun ctx -> render_navigation dispatch (Signal.constant ctx.ui_scheduler nav))
    | Button { label; on_press; on_navigate; variant; icon; children; _ } ->
        let navigate = Option.map (fun slot key ->
          dispatch ~slot ~args:(json_string "key" key)) on_navigate in
        content_sized_button children
          (render_button ?navigate ~label ~variant ~icon
            ~on_press:(fun () -> dispatch ~slot:on_press ~args:Json.Null)
            (List.map static (Array.to_list children)))
    | Text_input { search; multiline; value; placeholder; on_change; on_submit } ->
        scoped (fun ctx ->
          render_input ~multiline ~search ~text_signal:(Signal.constant ctx.ui_scheduler value) ~placeholder
          ~on_input:(fun value -> dispatch ~slot:on_change ~args:(json_string "value" value))
          ?on_submit:(match on_submit with
            | Some slot -> Some (fun () -> dispatch ~slot ~args:Json.Null)
            | None -> None)
          ())
    | Checkbox { checked; label; on_toggle } ->
        Ui_components.checkbox ~label ~checked
          ~on_toggle:(fun checked -> dispatch ~slot:on_toggle ~args:(json_bool "checked" checked))
          []
    | Date_picker { value; include_time; on_pick; on_clear } ->
        render_date_picker
          ~value
          ~include_time
          ~on_pick:(fun _ args -> dispatch ~slot:on_pick ~args)
          ~on_clear:(Option.map (fun slot () -> dispatch ~slot ~args:Json.Null) on_clear)
    | Select { value; placeholder; label; disabled; options; on_change } ->
        scoped (fun ctx ->
          let opened = Signal.state ctx.Lui_ui.ui_scheduler false in
          let active = Signal.value opened in
          let disabled_s = Signal.constant ctx.Lui_ui.ui_scheduler disabled in
          let close () = Runtime.signal_set opened false in
          box
            [ Ui_components.select_feedback ~disabled_signal:disabled_s @@
              Ui_components.with_props
                [ Ui_components.Prop.font_size "0.875rem"
                ; Ui_components.Prop.line_height "1.25rem" ] @@
              Ui_parts.string_prop Lui_protocol.BorderColorValue
                ~value:(reactive (fun is_open ->
                  if is_open && not disabled then "hsl(var(--ring))" else "hsl(var(--border))") active)
                (select ?label:(non_empty_label label) ~height:32 ~min_width:0
                   ~corner_radius:6 ~border_width:1
                   ~background:(reactive (fun is_open ->
                     if is_open && not disabled then Ui_components.control_hover else "hsl(var(--background))") active)
                   ~text:(select_display_text options value)
                   ~placeholder
                   ~disabled
                   ~on_press:(fun () ->
                     if not disabled && Array.length options > 0 then
                       Runtime.signal_set opened (not (Runtime.signal_get opened)))
                   ~on_dismiss:close
                   [])
            ; if_
                ~test:(reactive (fun is_open ->
                  is_open && not disabled && Array.length options > 0) active)
                (Ui_components.menu_card ~key:"plugin-select-menu" ~cls:"ls-select-content"
                   ~anchor:`below ~anchor_alignment:`start ~offset:4. ~max_height:280
                   ~on_dismiss:close
                   (List.mapi
                      (fun index (opt : Plugin_ui.select_option) ->
                        Ui_components.dropdown_menu_item
                          ~key:("plugin-select-opt-" ^ string_of_int index)
                          ~text:opt.opt_label
                          ?icon:(Option.map (fun name -> `app name) opt.opt_icon)
                          ~selection_placement:`leading
                          ~min_height:32
                          ~disabled:opt.opt_disabled
                          ~selected:(value = Some opt.opt_value)
                          ~on_press:(fun () ->
                            if not opt.opt_disabled then begin
                              close ();
                              dispatch ~slot:on_change ~args:(json_string "value" opt.opt_value)
                            end)
                          [])
                      (Array.to_list options))) ])
    | Popover { open_; side; align; offset; trigger; content; on_dismiss } ->
        let container children =
          if subtree_has_canvas trigger then
            column ~grow:1. ~min_width:0 ~min_height:0 children
          else box children
        in
        container
          (static trigger
           :: (if open_ then
                 [ Ui_components.popover_card ~key:"plugin-popover-card"
                     ~anchor:(popover_side_of side)
                     ~anchor_alignment:(popover_align_of align)
                     ~offset
                     ~on_dismiss:(fun () -> dispatch ~slot:on_dismiss ~args:Json.Null)
                     [ static content ] ]
               else []))
    | Split { sizing; gap; label; first; second; on_resize } ->
        let on_resize =
          Option.map
            (fun slot next ->
              if Float.is_finite next then
                dispatch ~slot ~args:(split_resize_args sizing next))
            on_resize
        in
        split ~gap ~grow:1. ~min_width:0 ~min_height:0 ?label:(non_empty_label label)
          ~sizing:(lui_split_sizing sizing) ?on_resize
          (static first) (static second)
    | Link { label; url_target } -> link ~url:url_target ~text:label []
    | Image { image_source; image_allow_private; alt; width; height; min_width; min_height; max_width; max_height } ->
        image ~url:(image_url image_source) ~alt ?width ?height ?min_width ?min_height ?max_width ?max_height
          ~data_attrs:(image_policy_attrs image_allow_private) []
    | Media { media_kind; media_source; width; height; _ } ->
        media_element media_kind media_source width height
    | Math { tex; display; color; font_size } -> Logseq_katex.el ~block:false ~display ~tex ?color ?font_size ()
    | Circle { diameter; fill; stroke; stroke_width } ->
        circle_element diameter fill stroke stroke_width
    | Slider { value; label; on_change } ->
        slider ~width:120 ~height:20 ~value ~label
          ~on_change:(fun next -> dispatch ~slot:on_change ~args:(Json.Object ["value", Json.Number next]))
          []
    | Overlay { alignment; children } ->
        overlay ~alignment:(overlay_align_of alignment)
          (List.mapi
             (fun index child ->
               let rendered = static child in
               if index = 0 then rendered
               else
                 match Plugin_ui.unwrap_keyed child with
                 | Aligned aligned -> align (overlay_align_of aligned.alignment) rendered
                 | _ -> rendered)
             (Array.to_list children))
    | Aligned { child; _ } -> static child
    | Hoverable { child; opacity; on_hover } ->
        box ~opacity
          ~on_pointer_enter:(fun () -> dispatch ~slot:on_hover ~args:(json_bool "hovered" true))
          ~on_pointer_leave:(fun () -> dispatch ~slot:on_hover ~args:(json_bool "hovered" false))
          [static child]
    | Column { layout; gap; padding; padding_horizontal; padding_vertical; main; cross; background; border_color; border_width; corner_radius; shadow; hover_background; hover_border_color; hover_opacity; pressed_background; pressed_opacity; cursor; width; min_width; max_width; height; min_height; max_height; width_viewport; height_viewport; grow; shrink; flex_basis; on_press; on_context_menu; children } ->
        let grow, min_width, min_height =
          resolve_flex_fill ~has_canvas:(Array.exists subtree_has_canvas children) ~grow ~min_width ~min_height
        in
        let on_press_handler =
          Option.map (fun slot () -> dispatch ~slot ~args:Json.Null) on_press
        in
        let on_context_menu_handler =
          Option.map (fun slot detail ->
            dispatch ~slot ~args:(context_menu_args detail))
            on_context_menu
        in
        let cursor = container_cursor on_press cursor in
        with_container_props ~shadow ~width_viewport ~height_viewport
          ~hover_background ~hover_border_color ~hover_opacity
          ~pressed_background ~pressed_opacity ~cursor
          (column ?data_attrs:(container_data_attrs ?layout ~pressable:(Option.is_some on_press) ()) ~gap ~padding ?padding_horizontal ?padding_vertical ?main:(main_align_of main) ?cross:(cross_align_of cross) ?background:(resolved_color_opt background) ?border_color:(resolved_color_opt border_color)
             ?border_width:(optional_positive border_width) ?corner_radius:(optional_positive corner_radius)
             ?width ?min_width ?max_width ?height ?min_height ?max_height ?grow ?shrink ?flex_basis
             ?on_press:on_press_handler ?on_context_menu:on_context_menu_handler
             (List.map static (Array.to_list children)))
    | Row { gap; padding; padding_horizontal; padding_vertical; main; cross; background; border_color; border_width; corner_radius; shadow; hover_background; hover_border_color; hover_opacity; pressed_background; pressed_opacity; cursor; width; min_width; max_width; height; min_height; max_height; width_viewport; height_viewport; grow; shrink; flex_basis; flex_wrap; on_press; on_context_menu; children } ->
        let grow, min_width, min_height =
          resolve_flex_fill ~has_canvas:(Array.exists subtree_has_canvas children) ~grow ~min_width ~min_height
        in
        let on_press_handler =
          Option.map (fun slot () -> dispatch ~slot ~args:Json.Null) on_press
        in
        let on_context_menu_handler =
          Option.map (fun slot detail ->
            dispatch ~slot ~args:(context_menu_args detail))
            on_context_menu
        in
        let cursor = container_cursor on_press cursor in
        with_container_props ~shadow ~width_viewport ~height_viewport
          ~hover_background ~hover_border_color ~hover_opacity
          ~pressed_background ~pressed_opacity ~cursor
          (row ?data_attrs:(container_data_attrs ~pressable:(Option.is_some on_press) ()) ~gap ~padding ?padding_horizontal ?padding_vertical ?main:(main_align_of main) ?cross:(cross_align_of cross) ?background:(resolved_color_opt background) ?border_color:(resolved_color_opt border_color)
             ?border_width:(optional_positive border_width) ?corner_radius:(optional_positive corner_radius)
             ?width ?min_width ?max_width ?height ?min_height ?max_height ?grow ?shrink ?flex_basis
             ~flex_wrap:(if flex_wrap then `wrap else `nowrap)
             ?on_press:on_press_handler ?on_context_menu:on_context_menu_handler
             (List.map static (Array.to_list children)))
    | Grid { columns; gap; padding; cross; min_width; min_height; grow; children } ->
        let grow, min_width, min_height =
          resolve_flex_fill ~has_canvas:(Array.exists subtree_has_canvas children) ~grow ~min_width ~min_height
        in
        grid ~columns ~gap ~padding ?cross:(cross_align_of cross) ?grow ?min_width ?min_height
          (List.map static (Array.to_list children))
    | Scroll { child; viewport = Some (anchor, _); _ } ->
        list ~scroll_end_pin:(anchor = `End) ~grow:1. ~min_height:0 [static child]
    | Scroll { child; orientation; viewport = None } -> scroll ~orientation:(match orientation with Plugin_ui.Scroll_vertical -> `vertical | Plugin_ui.Scroll_horizontal -> `horizontal) [static child]
    | Divider -> divider []
    | Spacer { size } -> (
        match size with
        | Px n -> spacer ~width:n ~height:n []
        | Fraction f -> spacer ~grow:f []
        | Hug -> spacer [])
    | Progress { value } -> progress ~value []
    | Canvas { children; background; offset_x; offset_y; scale; cursor; _ } ->
        let rendered =
          Array.to_list children
          |> List.map (fun child ->
               match child with
               | Canvas_node { key; x; y; child; _ } ->
                   [ positioned_canvas_node key
                       (offset_x +. (x *. scale)) (offset_y +. (y *. scale))
                       (static (scale_node scale child)) ]
               | Canvas_path { key; x; y; commands; stroke; stroke_width } ->
                   static_paint_element key "plugin-canvas-path" offset_x offset_y
                     (compile_paint_path x y commands stroke stroke_width scale)
               | Canvas_layer { key; x; y; shapes } ->
                   static_paint_element key "plugin-canvas-layer" offset_x offset_y
                     (compile_paint_layer x y shapes scale))
          |> List.concat
        in
        let plugin_cursor = Option.map canvas_cursor_name cursor in
        (match resolved_color_opt background with
         | Some background -> canvas_container ?plugin_cursor ~background rendered
         | None -> canvas_container ?plugin_cursor rendered)
    | Rich_text { runs } -> render_inline_runs static runs
    | Drop_target target -> render_drop_target static target
    | Drag_source source -> render_drag_source dispatch static source
    | Block { uuid; editable } -> block_embed [] uuid editable
  in
  static node

let () = Plugin_renderer_hooks.render_tree_hook := (fun dispatch tree -> render dispatch tree)
