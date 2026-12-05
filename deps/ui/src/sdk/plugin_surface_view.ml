(* Renders a validated plugin UI tree as host-owned LUI widgets. The tree
   is data decoded through Plugin_ui; events are opaque callback slots
   routed back to the owning plugin runtime by the dispatch function the
   host injects here. The plugin cannot reach pixels, the DOM, or host
   components beyond this closed vocabulary.

   Update model: panels mount once per structural fingerprint. Props that
   the platform can update in place (text content, input value, checkbox
   state, progress) are lensed into the surface signal as reactive props,
   so a plugin re-render that only changes values never remounts nodes —
   in particular a focused input keeps focus while typing. Changes to any
   static prop (styles, layout, labels without signal variants) or to the
   tree shape change the fingerprint and remount the panel. *)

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

type wheel_handler =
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

let dispatch_wheel key ~x ~y ~delta_x ~delta_y ~ctrl ~shift ~alt ~meta =
  match Hashtbl.find_opt wheel_handlers key with
  | Some handler ->
      handler ~x ~y ~delta_x ~delta_y ~ctrl ~shift ~alt ~meta;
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

(* After an authoritative reset, the echo entries must not be forgotten
   immediately: change events already queued behind the reset can still
   re-publish those exact values later. Keep a bounded multiset of retired
   echoes and suppress one occurrence when it comes back. Active post-reset
   input is checked first, so typing the same text again is not mistaken
   for a stale echo. *)
let retire_input_echoes pending retired =
  let rec keep count acc = function
    | [] -> List.rev acc
    | value :: rest ->
        if count >= 128 then List.rev acc
        else keep (count + 1) (value :: acc) rest
  in
  keep 0 [] (pending @ retired)

let consume_retired_input_echo value retired =
  let rec scan before = function
    | [] -> None
    | echo :: after ->
        if echo = value then Some (List.rev_append before after)
        else scan (echo :: before) after
  in
  scan [] retired

(* structural identity: node kinds, child counts, and every prop that
   cannot be updated in place. Lensed props (text content/foreground,
   button text, input text/placeholder, checkbox text/checked state,
   progress value) are excluded — they flow through signals instead. *)
let text_align_of = function
  | Some "center" -> Some `center
  | Some "end" -> Some `end_
  | _ -> None

let cross_align_of = function
  | Some "center" -> Some `center
  | Some "end" -> Some `end_
  | Some "start" -> Some `start
  | _ -> None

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

let lui_variant = function
  | Plugin_ui.Default -> `default
  | Primary -> `primary
  | Outline -> `outline
  | Ghost -> `ghost
  | Destructive -> `destructive

let rec fingerprint node buffer =
  let open Plugin_ui in
  let str s = Buffer.add_string buffer s in
  let chr c = Buffer.add_char buffer c in
  let num n = str (string_of_int n) in
  let opt f = function None -> chr '-' | Some v -> f v in
  let flt v = str (string_of_float v) in
  let color c = num (String.length c); chr ':'; str c in
  match node with
  | Text { style; _ } ->
      chr 'T';
      opt flt style.size; chr ',';
      opt num style.weight; chr ',';
      opt flt style.line_height; chr ',';
      opt color style.color; chr ',';
      str (if style.mono then "1" else "0"); chr ',';
      opt str style.align
  | Button { variant; icon; children; _ } ->
      chr 'B'; chr (match variant with
        | Plugin_ui.Default -> 'd' | Primary -> 'p' | Outline -> 'o'
        | Ghost -> 'g' | Destructive -> 'x');
      (match icon with None -> chr '-' | Some name -> num (String.length name); chr ':'; str name);
      num (Array.length children);
      Array.iter (fun child -> chr ';'; fingerprint child buffer) children
  | Text_input { on_submit; _ } ->
      chr 'I'; str (match on_submit with Some _ -> "1" | None -> "0")
  | Checkbox { label; _ } -> chr 'C'; num (String.length label); chr ':'; str label
  | Link { label; url_target } ->
      chr 'L';
      num (String.length label); chr ':'; str label;
      num (String.length url_target); chr ':'; str url_target
  | Image { image_source; alt; width; height; min_width; min_height; max_width; max_height } ->
      chr 'R';
      num (String.length image_source); chr ':'; str image_source; chr ',';
      num (String.length alt); chr ':'; str alt; chr ',';
      opt num width; chr ','; opt num height; chr ',';
      opt num min_width; chr ','; opt num min_height; chr ',';
      opt num max_width; chr ','; opt num max_height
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
  | Column { gap; padding; cross; background; border_color; border_width; corner_radius; shadow; grow; width; height; children } ->
      chr 'M'; num gap; chr ','; num padding; chr ',';
      opt str cross; chr ','; opt color background; chr ','; opt color border_color; chr ',';
      num border_width; chr ','; num corner_radius; chr ','; str (if shadow then "1" else "0"); chr ',';
      opt flt grow; chr ',';
      opt num width; chr ','; opt num height; chr ',';
      num (Array.length children);
      Array.iter (fun child -> chr ';'; fingerprint child buffer) children
  | Row { gap; padding; cross; background; border_color; border_width; corner_radius; shadow; grow; width; height; children } ->
      chr 'R'; num gap; chr ','; num padding; chr ',';
      opt str cross; chr ','; opt color background; chr ','; opt color border_color; chr ',';
      num border_width; chr ','; num corner_radius; chr ','; str (if shadow then "1" else "0"); chr ',';
      opt flt grow; chr ',';
      opt num width; chr ','; opt num height; chr ',';
      num (Array.length children);
      Array.iter (fun child -> chr ';'; fingerprint child buffer) children
  | Grid { columns; gap; padding; children } ->
      chr 'G'; num columns; chr ','; num gap; chr ','; num padding; chr ',';
      num (Array.length children);
      Array.iter (fun child -> chr ';'; fingerprint child buffer) children
  | Scroll { child; grow } -> chr 'S'; opt flt grow; chr ','; fingerprint child buffer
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
  | Canvas { children = _; background; offset_x; offset_y; scale; pan_enabled; on_pointer; on_wheel; on_viewport; on_measure } ->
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
   flow through the lensed position signals. *)
let canvas_child_key (child : Plugin_ui.canvas_child) =
  match child with
  | Plugin_ui.Canvas_node positioned -> positioned.key
  | Plugin_ui.Canvas_path path -> path.key

let canvas_child_identity (child : Plugin_ui.canvas_child) =
  let buffer = Buffer.create 128 in
  (match child with
   | Plugin_ui.Canvas_node { key; measure; child; _ } ->
       Buffer.add_char buffer 'n';
       Buffer.add_string buffer key; Buffer.add_char buffer ',';
       Buffer.add_string buffer (if measure then "1" else "0");
       Buffer.add_char buffer ',';
       fingerprint child buffer
   | Plugin_ui.Canvas_path { key; x; y; commands; stroke; stroke_width } ->
       let num n = Buffer.add_string buffer (string_of_int n) in
       let flt v = Buffer.add_string buffer (string_of_float v) in
       Buffer.add_char buffer 'p';
       Buffer.add_string buffer key; Buffer.add_char buffer ',';
       flt x; Buffer.add_char buffer ',';
       flt y; Buffer.add_char buffer ',';
       Buffer.add_string buffer stroke; Buffer.add_char buffer ',';
       flt stroke_width; Buffer.add_char buffer ',';
       num (Array.length commands);
       Array.iter
         (fun (command : Plugin_ui.path_command) ->
           Buffer.add_char buffer ';';
           match command with
           | Move_to { x; y } ->
               Buffer.add_char buffer 'm'; flt x; Buffer.add_char buffer ','; flt y
           | Line_to { x; y } ->
               Buffer.add_char buffer 'l'; flt x; Buffer.add_char buffer ','; flt y
           | Cubic_to { x1; y1; x2; y2; x; y } ->
               Buffer.add_char buffer 'c'; flt x1; Buffer.add_char buffer ','; flt y1;
               Buffer.add_char buffer ','; flt x2; Buffer.add_char buffer ','; flt y2;
               Buffer.add_char buffer ','; flt x; Buffer.add_char buffer ','; flt y)
         commands);
  (canvas_child_key child, Buffer.contents buffer)

(* Lens paths are positional inside ordinary containers, but canvas
   children are addressed by their stable key. A keyed canvas child can
   move to another index when siblings mount or unmount; keeping an index
   in the path would make every lensed prop inside that child read the
   wrong subtree (or fall back to its stale mount-time value) after a
   re-rooting replacement. *)
type path_segment =
  | Child_index of int
  | Canvas_key of string

type path = path_segment list

let rec at_path root path =
  let open Plugin_ui in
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
      | Child_index index, Overlay overlay when index >= 0 && index < Array.length overlay.children ->
          at_path overlay.children.(index) rest
      | Child_index index, Button button when index >= 0 && index < Array.length button.children ->
          at_path button.children.(index) rest
      | Child_index 0, Scroll scroll -> at_path scroll.child rest
      | Child_index 0, Aligned aligned -> at_path aligned.child rest
      | Child_index 0, Hoverable hoverable -> at_path hoverable.child rest
      | Canvas_key key, Canvas canvas -> (
          match
            Array.find_opt
              (fun child -> match child with
                | Canvas_node positioned -> positioned.key = key
                | Canvas_path _ -> false)
              canvas.children
          with
          | Some (Canvas_node { child; _ }) -> at_path child rest
          | _ -> None)
      | _ -> None)

let path_scope_segment = function
  | Child_index index -> "i" ^ string_of_int index
  | Canvas_key key -> "k" ^ string_of_int (String.length key) ^ "-" ^ key

(* host outliner embed: the plugin names a block, the host loads the
   subtree once, keeps it fresh through sync broadcasts, and renders it
   with the same machinery the sidebar uses — editing included. The embed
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
let circle_commands diameter : Lui_elements.paint_path_command list =
  let radius = float_of_int diameter /. 2. in
  let kappa = 0.5522847498307936 *. radius in
  let cx = radius and cy = radius in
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

let circle_element diameter fill stroke stroke_width =
  let commands = circle_commands diameter in
  let fill_op = Lui_elements.fill_path ~commands ~color:fill in
  let ops =
    match stroke with
    | Some stroke when stroke_width > 0. ->
        [ fill_op
        ; Lui_elements.stroke_path ~commands ~color:stroke ~width:stroke_width ~cap:`round ~join:`round ]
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

(* connector paint: the typed vector paint primitive. Commands are
   authored relative to the path origin; the paint element is sized to
   the command bbox (control points included — a conservative curve
   bound) padded by the stroke margin, with coordinates re-authored in
   that local frame so native backends never clip visible ink. *)
let lui_command (command : Plugin_ui.path_command) : Lui_elements.paint_path_command =
  match command with
  | Move_to { x; y } -> Move_to (x, y)
  | Line_to { x; y } -> Line_to (x, y)
  | Cubic_to { x1; y1; x2; y2; x; y } -> Cubic_to (x1, y1, x2, y2, x, y)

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
          acc |> grow x1 y1 |> grow x2 y2 |> grow x y)
    None commands

let shift_command dx dy (command : Plugin_ui.path_command) : Lui_elements.paint_path_command =
  match command with
  | Move_to { x; y } -> Move_to (x -. dx, y -. dy)
  | Line_to { x; y } -> Line_to (x -. dx, y -. dy)
  | Cubic_to { x1; y1; x2; y2; x; y } ->
      Cubic_to (x1 -. dx, y1 -. dy, x2 -. dx, y2 -. dy, x -. dx, y -. dy)

let path_paint_element origin_x origin_y commands stroke stroke_width =
  match path_bbox commands with
  | None -> []
  | Some (minx, miny, maxx, maxy) ->
      let margin = (stroke_width /. 2.) +. 1. in
      let local_x = minx -. margin and local_y = miny -. margin in
      let width = max 1 (int_of_float (Float.ceil (maxx -. minx +. (2. *. margin)))) in
      let height = max 1 (int_of_float (Float.ceil (maxy -. miny +. (2. *. margin)))) in
      let ops =
        [ Lui_elements.stroke_path
            ~commands:(Array.to_list commands |> List.map (shift_command local_x local_y))
            ~color:stroke ~width:stroke_width ~cap:`round ~join:`round ]
      in
      [ positioned_element (origin_x +. local_x) (origin_y +. local_y)
          (Ui_components.with_props
             [ Ui_components.Prop.pointer_enabled false ]
             (Lui_elements.paint ~width ~height ~ops [])) ]

let scale_command factor (command : Plugin_ui.path_command) : Plugin_ui.path_command =
  match command with
  | Move_to { x; y } -> Move_to { x = x *. factor; y = y *. factor }
  | Line_to { x; y } -> Line_to { x = x *. factor; y = y *. factor }
  | Cubic_to { x1; y1; x2; y2; x; y } ->
      Cubic_to
        { x1 = x1 *. factor; y1 = y1 *. factor
        ; x2 = x2 *. factor; y2 = y2 *. factor
        ; x = x *. factor; y = y *. factor }

let scaled_commands factor commands = Array.map (scale_command factor) commands

let path_paint_element_viewport ctx viewport_s origin_x origin_y commands stroke stroke_width =
  match path_bbox commands with
  | None -> []
  | Some (minx, miny, maxx, maxy) ->
      let margin = (stroke_width /. 2.) +. 1. in
      let local_x = minx -. margin and local_y = miny -. margin in
      let width = max 1 (int_of_float (Float.ceil (maxx -. minx +. (2. *. margin)))) in
      let height = max 1 (int_of_float (Float.ceil (maxy -. miny +. (2. *. margin)))) in
      let ops =
        [ Lui_elements.stroke_path
            ~commands:(Array.to_list commands |> List.map (shift_command local_x local_y))
            ~color:stroke ~width:stroke_width ~cap:`round ~join:`round ]
      in
      let x_signal =
        Logseq_el.own ctx
          (Signal.map
             (fun (offset_x, _, _) -> offset_x +. origin_x +. local_x)
             viewport_s)
      in
      let y_signal =
        Logseq_el.own ctx
          (Signal.map
             (fun (_, offset_y, _) -> offset_y +. origin_y +. local_y)
             viewport_s)
      in
      [ positioned_element_signal x_signal y_signal
          (Ui_components.with_props
             [ Ui_components.Prop.pointer_enabled false ]
             (Lui_elements.paint ~width ~height ~ops [])) ]

let canvas_container ?key ?background ?wheel_key ?on_pointer_down ?on_pointer_move ?on_pointer_up ?on_pointer_cancel children =
  let data_attrs =
    match wheel_key with
    | Some key -> [ "data-plugin-canvas-wheel", key ]
    | None -> []
  in
  Ui_components.with_props
    [ Ui_components.Prop.position `relative
    ; Ui_components.Prop.overflow `hidden ]
    (box ?key ~grow:1. ~container_relative_frame:`both ?background
       ~style_class:"plugin-canvas" ~pointer_capture:true ~data_attrs
       ?on_pointer_down ?on_pointer_move ?on_pointer_up ?on_pointer_cancel children)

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
            | Plugin_ui.Canvas_path _ -> false)
          canvas.children
      with
      | Some (Plugin_ui.Canvas_node positioned) -> (
          match axis with `x -> positioned.x | `y -> positioned.y)
      | _ -> fallback)
  | _ -> fallback

let scaled_px zoom n =
  if zoom = 1. then n
  else max 0 (int_of_float (Float.floor ((float_of_int n *. zoom) +. 0.5)))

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
    | Text_input _ | Checkbox _ | Link _ | Divider | Progress _ | Block _ | Slider _ -> node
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
    | Column column ->
        Column
          { column with
            gap = scaled_px zoom column.gap
          ; padding = scaled_px zoom column.padding
          ; border_width = scaled_px zoom column.border_width
          ; corner_radius = scaled_px zoom column.corner_radius
          ; children = children column.children }
    | Row row ->
        Row
          { row with
            gap = scaled_px zoom row.gap
          ; padding = scaled_px zoom row.padding
          ; border_width = scaled_px zoom row.border_width
          ; corner_radius = scaled_px zoom row.corner_radius
          ; children = children row.children }
    | Grid grid ->
        Grid
          { grid with
            gap = scaled_px zoom grid.gap
          ; padding = scaled_px zoom grid.padding
          ; children = children grid.children }
    | Overlay overlay -> Overlay { overlay with children = children overlay.children }
    | Aligned aligned -> Aligned { aligned with child = scale_node zoom aligned.child }
    | Hoverable hoverable -> Hoverable { hoverable with child = scale_node zoom hoverable.child }
    | Scroll scroll -> Scroll { child = scale_node zoom scroll.child; grow = scroll.grow }
    | Spacer { size = Px n } -> Spacer { size = Px (scaled_px zoom n) }
    | Spacer _ -> node
    | Canvas _ -> node

(* Canvas surfaces are viewport content, not inline content: every
   container on the ancestor chain must participate in flexible layout or
   the canvas' own [grow]/100% frame has no definite space to fill. Before
   explicit grow entered the closed vocabulary the host inferred that
   propagation structurally; containers whose subtree carries a canvas
   still grow by default, while an explicit grow value always wins. *)
let rec subtree_has_canvas node =
  let open Plugin_ui in
  let children nodes = Array.exists subtree_has_canvas nodes in
  match node with
  | Canvas _ -> true
  | Column column -> children column.children
  | Row row -> children row.children
  | Grid grid -> children grid.children
  | Overlay overlay -> children overlay.children
  | Button button -> children button.children
  | Aligned aligned -> subtree_has_canvas aligned.child
  | Hoverable hoverable -> subtree_has_canvas hoverable.child
  | Scroll scroll -> subtree_has_canvas scroll.child
  | Text _ | Text_input _ | Checkbox _ | Link _ | Image _ | Math _ | Divider | Spacer _
  | Progress _ | Block _ | Circle _ | Slider _ -> false

let flex_fill filled explicit_grow =
  match explicit_grow with
  | Some growth -> (Some growth, Some 0, Some 0)
  | None -> if filled then (Some 1., Some 0, Some 0) else (None, None, None)

let plugin_panel_shadow = "0 10px 15px -3px rgb(0 0 0 / 0.1), 0 4px 6px -4px rgb(0 0 0 / 0.1)"

let with_panel_shadow shadow elem =
  if shadow then Ui_components.with_props [ Ui_components.Prop.shadow plugin_panel_shadow ] elem else elem

let optional_positive n = if n > 0 then Some n else None

(* Composite plugin buttons are clickable containers, not fixed-height
   native text controls. The design-system recipe correctly gives plain
   buttons a 40px control height, but applying that fixed height to a
   composed subtree compresses tall content (notably fraction math) into
   the remaining row space. Composed content must instead establish the
   button height. *)
let content_sized_button children elem =
  if Array.length children > 0 then
    Ui_components.with_props [ Ui_components.Prop.height_auto ] elem
  else elem

let rec render_signaled dispatch tree_s path node =
  let open Plugin_ui in
  let fire extract args =
    match slot_at (Signal.get tree_s) path extract with
    | Some slot -> dispatch ~slot ~args
    | None -> () in
  match node with
  | Text { content; style } ->
      let font_size = Option.map (fun n -> Printf.sprintf "%.6gpx" n) style.size in
      let line_height = Option.map (fun n -> Printf.sprintf "%.6gpx" n) style.line_height in
      let font_family = if style.mono then Some "monospace" else None in
      text
        ~value:(reactive (fun tree -> match at_path tree path with
          | Some (Text text) -> text.content | _ -> content) tree_s)
        ?font_size ?font_weight:style.weight ?line_height ?foreground:style.color ?font_family
        ?text_alignment:(text_align_of style.align)
        []
  | Button { label; variant; icon; children; _ } ->
      (* design-system buttons, not bare primitives: plugin chrome must
         be indistinguishable from host chrome in both themes *)
      let visible_text =
        (* the label is accessibility text, not visible content: visible
           content is the children when composed, the icon when iconic,
           and the label only for plain text buttons *)
        if Array.length children > 0 || icon <> None then ""
        else label in
      content_sized_button children
        (Ui_components.button
          ~text:visible_text
          ~variant:(lui_variant variant)
          ~label
          ?icon:(Option.map (fun name -> `app name) icon)
          ~text_alignment:`center
          ~on_press:(fun () ->
            fire (function Button button -> Some button.on_press | _ -> None) Json.Null)
          (List.mapi (fun index child -> render_signaled dispatch tree_s (path @ [Child_index index]) child)
             (Array.to_list children)))
  | Text_input { value; placeholder; on_submit; _ } ->
      let pending_echoes = ref [] in
      let retired_echoes = ref [] in
      let local_value = ref value in
      let accepted_authoritative = ref value in
      let last_tree_value = ref value in
      let reconciled_text tree =
        let tree_value =
          match at_path tree path with
          | Some (Text_input input) -> input.value
          | _ -> value
        in
        if tree_value <> !last_tree_value then begin
          last_tree_value := tree_value;
          match keep_newer_input_echo tree_value !pending_echoes with
          | Some newer ->
              pending_echoes := newer;
              accepted_authoritative := tree_value
          | None -> (
              match consume_retired_input_echo tree_value !retired_echoes with
              | Some retired ->
                  (* A pre-reset echo arriving late is not a new plugin
                     write. Leave the programmatic value authoritative. *)
                  retired_echoes := retired
              | None ->
                  (* A value outside every echo sequence is an authoritative
                     plugin reset/transformation and wins immediately. Echoes
                     already in flight are retired rather than forgotten:
                     their late re-publication must not resurrect text that
                     this reset just cleared. *)
                  retired_echoes := retire_input_echoes !pending_echoes !retired_echoes;
                  pending_echoes := [];
                  local_value := tree_value;
                  accepted_authoritative := tree_value)
        end;
        if !pending_echoes = [] then !accepted_authoritative else !local_value
      in
      Ui_components.input
        ~text:(reactive reconciled_text tree_s)
        ~placeholder:(reactive (fun tree -> match at_path tree path with
          | Some (Text_input input) -> input.placeholder | _ -> placeholder) tree_s)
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
        []
  | Checkbox { checked; label; _ } ->
      Ui_components.checkbox
        ~label
        ~checked:(reactive (fun tree -> match at_path tree path with
          | Some (Checkbox checkbox) -> checkbox.checked | _ -> checked) tree_s)
        ~on_toggle:(fun checked ->
          fire (function Checkbox checkbox -> Some checkbox.on_toggle | _ -> None)
            (json_bool "checked" checked))
        []
  | Link { label; url_target } -> link ~url:url_target ~text:label []
  | Image { image_source; alt; width; height; min_width; min_height; max_width; max_height } ->
      image ~url:(image_url image_source) ~alt ?width ?height ?min_width ?min_height ?max_width ?max_height []
  | Math { tex; display; color; font_size } -> Logseq_katex.el ~block:false ~display ~tex ?color ?font_size ()
  | Circle { diameter; fill; stroke; stroke_width } ->
      circle_element diameter fill stroke stroke_width
  | Slider { value; label; _ } ->
      slider
        ~value:(reactive (fun tree -> match at_path tree path with
          | Some (Slider slider) -> slider.value | _ -> value) tree_s)
        ~label
        ~on_change:(fun next ->
          fire (function Slider slider -> Some slider.on_change | _ -> None)
            (Json.Object ["value", Json.Number next]))
        []
  | Overlay { alignment; children } ->
      let grow, min_width, min_height = flex_fill (Array.exists subtree_has_canvas children) None in
      overlay ~alignment:(overlay_align_of alignment) ?grow ?min_width ?min_height
        (List.mapi
           (fun index child ->
             let rendered = render_signaled dispatch tree_s (path @ [Child_index index]) child in
             if index = 0 then rendered
             else
               match child with
               | Aligned aligned -> align (overlay_align_of aligned.alignment) rendered
               | _ -> rendered)
           (Array.to_list children))
  | Aligned { child; _ } ->
      render_signaled dispatch tree_s (path @ [Child_index 0]) child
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
        [render_signaled dispatch tree_s (path @ [Child_index 0]) child]
  | Column { gap; padding; cross; background; border_color; border_width; corner_radius; shadow; grow = explicit_grow; width; height; children } ->
      let grow, min_width, min_height = flex_fill (Array.exists subtree_has_canvas children) explicit_grow in
      with_panel_shadow shadow
        (column ~gap ~padding ?cross:(cross_align_of cross) ?background ?border_color
           ?border_width:(optional_positive border_width) ?corner_radius:(optional_positive corner_radius)
           ?width ?height ?grow ?min_width ?min_height
           (List.mapi (fun index child -> render_signaled dispatch tree_s (path @ [Child_index index]) child)
              (Array.to_list children)))
  | Row { gap; padding; cross; background; border_color; border_width; corner_radius; shadow; grow = explicit_grow; width; height; children } ->
      let grow, min_width, min_height = flex_fill (Array.exists subtree_has_canvas children) explicit_grow in
      with_panel_shadow shadow
        (row ~gap ~padding ?cross:(cross_align_of cross) ?background ?border_color
           ?border_width:(optional_positive border_width) ?corner_radius:(optional_positive corner_radius)
           ?width ?height ?grow ?min_width ?min_height
           (List.mapi (fun index child -> render_signaled dispatch tree_s (path @ [Child_index index]) child)
              (Array.to_list children)))
  | Grid { columns; gap; padding; children } ->
      let grow, min_width, min_height = flex_fill (Array.exists subtree_has_canvas children) None in
      grid ~columns ~gap ~padding ?grow ?min_width ?min_height
        (List.mapi (fun index child -> render_signaled dispatch tree_s (path @ [Child_index index]) child)
           (Array.to_list children))
  | Scroll { child; grow = explicit_grow } ->
      let grow, min_width, min_height = flex_fill (subtree_has_canvas child) explicit_grow in
      scroll ?grow ?min_width ?min_height
        [render_signaled dispatch tree_s (path @ [Child_index 0]) child]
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
  | Canvas { children; background; offset_x; offset_y; scale; pan_enabled; on_wheel; _ } ->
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
        let wheel_key =
          match on_wheel with
          | None -> None
          | Some _ ->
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
                   (fun ~x ~y ~delta_x ~delta_y ~ctrl ~shift ~alt ~meta ->
                     pending_wheel := Some
                       (match !pending_wheel with
                        | Some (_, _, acc_x, acc_y, _, _, _, _) ->
                            (x, y, acc_x +. delta_x, acc_y +. delta_y, ctrl, shift, alt, meta)
                        | None -> (x, y, delta_x, delta_y, ctrl, shift, alt, meta));
                     if not !wheel_scheduled then begin
                       wheel_scheduled := true;
                       (!Runtime.schedule_flush) deliver_wheel
                     end))
        in
        let on_pointer_down (detail : Lui_protocol.pointer_detail) =
          if pan_enabled then
            pan_start := Some (detail.x, detail.y, Runtime.signal_get viewport_st);
          fire_pointer "down" detail
        and on_pointer_move (detail : Lui_protocol.pointer_detail) =
          let x, y = world_point (Runtime.signal_get viewport_st) detail in
          let previous = !last_pointer in
          last_pointer := Some (x, y);
          (match !pan_start with
           | Some (start_x, start_y, (start_offset_x, start_offset_y, start_scale))
             when pan_enabled && detail.target_class = "plugin-canvas" ->
               Runtime.signal_set viewport_st
                 ( start_offset_x +. (detail.x -. start_x)
                 , start_offset_y +. (detail.y -. start_y)
                 , start_scale );
               fire_viewport ()
           | Some _ | None -> ());
          fire (function Canvas canvas -> canvas.on_pointer | _ -> None)
            (canvas_pointer_args "move" previous x y detail)
        and on_pointer_up (detail : Lui_protocol.pointer_detail) =
          pan_start := None;
          fire_pointer "up" detail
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
                        (render_signaled dispatch tree_s (path @ [Canvas_key key]) (scale_node scale child)))
                | Canvas_path { x; y; commands; stroke; stroke_width; _ } ->
                    Lui_elements.scoped (fun child_ctx ->
                      match path_paint_element_viewport child_ctx viewport_s (x *. scale) (y *. scale)
                        (scaled_commands scale commands) stroke (stroke_width *. scale) with
                      | element :: _ -> element
                      | [] -> spacer [])) ]
        in
        match background, wheel_key with
        | Some background, Some key ->
            canvas_container ~key ~wheel_key:key ~background ~on_pointer_down ~on_pointer_move ~on_pointer_up ~on_pointer_cancel rendered
        | Some background, None ->
            canvas_container ~background ~on_pointer_down ~on_pointer_move ~on_pointer_up ~on_pointer_cancel rendered
        | None, Some key ->
            canvas_container ~key ~wheel_key:key ~on_pointer_down ~on_pointer_move ~on_pointer_up ~on_pointer_cancel rendered
        | None, None -> canvas_container ~on_pointer_down ~on_pointer_move ~on_pointer_up ~on_pointer_cancel rendered)
  | Block { uuid; editable } ->
      (* the embed is host state, not tree data: it survives structural
         remounts of sibling content keyed only by position in the tree *)
      block_embed path uuid editable

(* static one-shot render for hosts without a signal channel *)
let render dispatch node =
  let rec static node =
    let open Plugin_ui in
    match node with
    | Text { content; style } ->
        let font_size = Option.map (fun n -> Printf.sprintf "%.6gpx" n) style.size in
        let line_height = Option.map (fun n -> Printf.sprintf "%.6gpx" n) style.line_height in
        let font_family = if style.mono then Some "monospace" else None in
        text ~value:content ?font_size ?font_weight:style.weight ?line_height
          ?foreground:style.color ?font_family
          ?text_alignment:(text_align_of style.align) []
    | Button { label; on_press; variant; icon; children; _ } ->
        content_sized_button children
          (Ui_components.button
            ~text:(if Array.length children > 0 || icon <> None then "" else label)
            ~variant:(lui_variant variant)
            ~label
            ?icon:(Option.map (fun name -> `app name) icon)
            ~text_alignment:`center
            ~on_press:(fun () -> dispatch ~slot:on_press ~args:Json.Null)
            (List.map static (Array.to_list children)))
    | Text_input { value; placeholder; on_change; on_submit } ->
        Ui_components.input ~text:value ~placeholder
          ~on_input:(fun value -> dispatch ~slot:on_change ~args:(json_string "value" value))
          ?on_submit:(match on_submit with
            | Some slot -> Some (fun () -> dispatch ~slot ~args:Json.Null)
            | None -> None)
          []
    | Checkbox { checked; label; on_toggle } ->
        Ui_components.checkbox ~label ~checked
          ~on_toggle:(fun checked -> dispatch ~slot:on_toggle ~args:(json_bool "checked" checked))
          []
    | Link { label; url_target } -> link ~url:url_target ~text:label []
    | Image { image_source; alt; width; height; min_width; min_height; max_width; max_height } ->
        image ~url:(image_url image_source) ~alt ?width ?height ?min_width ?min_height ?max_width ?max_height []
    | Math { tex; display; color; font_size } -> Logseq_katex.el ~block:false ~display ~tex ?color ?font_size ()
    | Circle { diameter; fill; stroke; stroke_width } ->
        circle_element diameter fill stroke stroke_width
    | Slider { value; label; on_change } ->
        slider ~value ~label
          ~on_change:(fun next -> dispatch ~slot:on_change ~args:(Json.Object ["value", Json.Number next]))
          []
    | Overlay { alignment; children } ->
        overlay ~alignment:(overlay_align_of alignment)
          (List.mapi
             (fun index child ->
               let rendered = static child in
               if index = 0 then rendered
               else
                 match child with
                 | Aligned aligned -> align (overlay_align_of aligned.alignment) rendered
                 | _ -> rendered)
             (Array.to_list children))
    | Aligned { child; _ } -> static child
    | Hoverable { child; opacity; on_hover } ->
        box ~opacity
          ~on_pointer_enter:(fun () -> dispatch ~slot:on_hover ~args:(json_bool "hovered" true))
          ~on_pointer_leave:(fun () -> dispatch ~slot:on_hover ~args:(json_bool "hovered" false))
          [static child]
    | Column { gap; padding; cross; background; border_color; border_width; corner_radius; shadow; grow = explicit_grow; width; height; children } ->
        let grow, min_width, min_height = flex_fill false explicit_grow in
        with_panel_shadow shadow
          (column ~gap ~padding ?cross:(cross_align_of cross) ?background ?border_color
             ?border_width:(optional_positive border_width) ?corner_radius:(optional_positive corner_radius)
             ?width ?height ?grow ?min_width ?min_height
             (List.map static (Array.to_list children)))
    | Row { gap; padding; cross; background; border_color; border_width; corner_radius; shadow; grow = explicit_grow; width; height; children } ->
        let grow, min_width, min_height = flex_fill false explicit_grow in
        with_panel_shadow shadow
          (row ~gap ~padding ?cross:(cross_align_of cross) ?background ?border_color
             ?border_width:(optional_positive border_width) ?corner_radius:(optional_positive corner_radius)
             ?width ?height ?grow ?min_width ?min_height
             (List.map static (Array.to_list children)))
    | Grid { columns; gap; padding; children } ->
        grid ~columns ~gap ~padding (List.map static (Array.to_list children))
    | Scroll { child; grow = explicit_grow } ->
        let grow, min_width, min_height = flex_fill false explicit_grow in
        scroll ?grow ?min_width ?min_height [static child]
    | Divider -> divider []
    | Spacer { size } -> (
        match size with
        | Px n -> spacer ~width:n ~height:n []
        | Fraction f -> spacer ~grow:f []
        | Hug -> spacer [])
    | Progress { value } -> progress ~value []
    | Canvas { children; background; offset_x; offset_y; scale; _ } ->
        let rendered =
          Array.to_list children
          |> List.map (fun child ->
               match child with
               | Canvas_node { key; x; y; child; _ } ->
                   [ positioned_canvas_node key
                       (offset_x +. (x *. scale)) (offset_y +. (y *. scale))
                       (static (scale_node scale child)) ]
               | Canvas_path { x; y; commands; stroke; stroke_width; _ } ->
                   path_paint_element (offset_x +. (x *. scale)) (offset_y +. (y *. scale))
                     (scaled_commands scale commands) stroke (stroke_width *. scale))
          |> List.concat
        in
        (match background with
         | Some background -> canvas_container ~background rendered
         | None -> canvas_container rendered)
    | Block { uuid; editable } -> block_embed [] uuid editable
  in
  static node

let () = Plugin_renderer_hooks.render_tree_hook := (fun dispatch tree -> render dispatch tree)
