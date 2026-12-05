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
  let inline_fp run =
    match run with
    | Inline_text { text; bold; italic } ->
        chr 't'; num (String.length text); chr ':'; str text;
        str (if bold then "b" else "-"); str (if italic then "i" else "-")
    | Inline_link { text; badge; target } ->
        chr 'l'; num (String.length text); chr ':'; str text; str (if badge then "b" else "-");
        (match target with
         | Inline_external url -> str "e"; num (String.length url); chr ':'; str url
         | Inline_page name -> str "p"; num (String.length name); chr ':'; str name
         | Inline_block uuid -> str "u"; num (String.length uuid); chr ':'; str uuid)
    | Inline_image { url; alt; width; height } ->
        chr 'i'; num (String.length url); chr ':'; str url; chr ',';
        num (String.length alt); chr ':'; str alt; chr ','; opt num width; chr ','; opt num height
  in
  let board_fp marker board =
    chr marker;
    num (String.length board.occurrence_id); chr ':'; str board.occurrence_id; chr ',';
    num board.revision; chr ','; num board.card_width; chr ',';
    num (Array.length board.board_columns);
    Array.iter
      (fun column ->
        chr ';'; num (String.length column.column_uuid); chr ':'; str column.column_uuid;
        num (String.length column.column_title); chr ':'; str column.column_title;
        num (Array.length column.column_cards);
        Array.iter
          (fun card ->
            chr ','; num (String.length card.card_uuid); chr ':'; str card.card_uuid;
            chr '.'; fingerprint card.card_body buffer)
          column.column_cards)
      board.board_columns
  in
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
  | Column { gap; padding; cross; background; border_color; border_width; corner_radius; shadow; width; height; children } ->
      chr 'M'; num gap; chr ','; num padding; chr ',';
      opt str cross; chr ','; opt color background; chr ','; opt color border_color; chr ',';
      num border_width; chr ','; num corner_radius; chr ','; str (if shadow then "1" else "0"); chr ',';
      opt num width; chr ','; opt num height; chr ',';
      num (Array.length children);
      Array.iter (fun child -> chr ';'; fingerprint child buffer) children
  | Row { gap; padding; cross; background; border_color; border_width; corner_radius; shadow; width; height; children } ->
      chr 'R'; num gap; chr ','; num padding; chr ',';
      opt str cross; chr ','; opt color background; chr ','; opt color border_color; chr ',';
      num border_width; chr ','; num corner_radius; chr ','; str (if shadow then "1" else "0"); chr ',';
      opt num width; chr ','; opt num height; chr ',';
      num (Array.length children);
      Array.iter (fun child -> chr ';'; fingerprint child buffer) children
  | Grid { columns; gap; padding; children } ->
      chr 'G'; num columns; chr ','; num gap; chr ','; num padding; chr ',';
      num (Array.length children);
      Array.iter (fun child -> chr ';'; fingerprint child buffer) children
  | Scroll { child } -> chr 'S'; fingerprint child buffer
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
  | Kanban_standard_board board -> board_fp 'q' board
  | Kanban_dnd_board board -> board_fp 'w' board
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
    | Kanban_standard_board board ->
        Kanban_standard_board
          { board with
            card_width = scaled_px zoom board.card_width
          ; board_columns =
              Array.map
                (fun column ->
                  { column with
                    column_cards =
                      Array.map (fun card -> { card with card_body = scale_node zoom card.card_body }) column.column_cards })
                board.board_columns }
    | Kanban_dnd_board board ->
        Kanban_dnd_board
          { board with
            card_width = scaled_px zoom board.card_width
          ; board_columns =
              Array.map
                (fun column ->
                  { column with
                    column_cards =
                      Array.map (fun card -> { card with card_body = scale_node zoom card.card_body }) column.column_cards })
                board.board_columns }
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
    | Scroll scroll -> Scroll { child = scale_node zoom scroll.child }
    | Spacer { size = Px n } -> Spacer { size = Px (scaled_px zoom n) }
    | Spacer _ -> node
    | Canvas _ -> node

(* Canvas surfaces are viewport content, not inline content: every
   container on the ancestor chain must participate in flexible layout or
   the canvas' own [grow]/100% frame has no definite space to fill. The
   closed plugin vocabulary has no grow property, so the host infers the
   propagation structurally — containers whose subtree carries a canvas
   grow, while sibling chrome keeps its intrinsic size. *)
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
  | Kanban_standard_board board | Kanban_dnd_board board ->
      Array.exists
        (fun column -> Array.exists (fun card -> subtree_has_canvas card.card_body) column.column_cards)
        board.board_columns
  | Text _ | Text_input _ | Checkbox _ | Link _ | Image _ | Math _ | Divider | Spacer _
  | Progress _ | Block _ | Circle _ | Slider _ | Rich_text _ -> false

let flex_fill filled =
  if filled then (Some 1., Some 0, Some 0) else (None, None, None)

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


(* Inline rich text is rendered from host-owned runs. Page and block links
   reuse the editor's semantic attributes so the document-level navigation,
   hover and accessibility paths behave exactly like ordinary outliner links. *)
let render_inline_runs render_child runs =
  let open Plugin_ui in
  let render_run index run =
    let key = "ir" ^ string_of_int index in
    match run with
    | Inline_text { text = value; bold; italic } ->
        text ~key ~value
          ?font_weight:(if bold then Some 700 else None)
          ?font_style:(if italic then Some `italic else None)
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
    | Inline_image { url; alt; width; height } ->
        image ~key ~url:(image_url url) ~alt ?width ?height []
  in
  ignore render_child;
  row ~flex_wrap:`wrap ~gap:0 ~cross:`center (List.mapi render_run (Array.to_list runs))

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

(* Semantic drag runtime lives outside the view closure. Every drag event can
   cause the plugin to push a mirroring tree; if the hit-test state lived in
   the element closure, that legitimate mid-gesture reconciliation would lose
   the gesture even when the captured native view survives. *)
type kanban_frame_map = (string, Lui_elements.frame) Hashtbl.t

type kanban_hit = {
  hit_column_uuid : string;
  hit_placement : string;
  hit_anchor_uuid : string option;
}

type kanban_gesture = {
  gesture_card_uuid : string;
  gesture_from_column_uuid : string;
  gesture_start_x : float;
  gesture_start_y : float;
  gesture_origin_x : float;
  gesture_origin_y : float;
  mutable gesture_active : bool;
  mutable gesture_target : kanban_hit option;
}

type kanban_runtime = {
  runtime_frames : kanban_frame_map;
  mutable runtime_columns : Plugin_ui.kanban_column array;
  mutable runtime_gesture : kanban_gesture option;
}

let kanban_runtimes : (string, kanban_runtime) Hashtbl.t = Hashtbl.create 8

let kanban_runtime board =
  match Hashtbl.find_opt kanban_runtimes board.Plugin_ui.occurrence_id with
  | Some runtime ->
      runtime.runtime_columns <- board.Plugin_ui.board_columns;
      runtime
  | None ->
      let runtime = { runtime_frames = Hashtbl.create 32; runtime_columns = board.Plugin_ui.board_columns; runtime_gesture = None } in
      if Hashtbl.length kanban_runtimes >= 64 then Hashtbl.reset kanban_runtimes;
      Hashtbl.replace kanban_runtimes board.Plugin_ui.occurrence_id runtime;
      runtime

let frame_key prefix uuid = prefix ^ uuid

let composed_card_frame runtime column_uuid card_uuid =
  match Hashtbl.find_opt runtime.runtime_frames (frame_key "c:" column_uuid),
        Hashtbl.find_opt runtime.runtime_frames (frame_key "k:" card_uuid) with
  | Some column_frame, Some card_frame ->
      Some Lui_elements.
        { x = column_frame.x +. card_frame.x
        ; y = column_frame.y +. card_frame.y
        ; width = card_frame.width
        ; height = card_frame.height }
  | _ -> None

let same_hit a b =
  match a, b with
  | Some a, Some b ->
      a.hit_column_uuid = b.hit_column_uuid
      && a.hit_placement = b.hit_placement
      && a.hit_anchor_uuid = b.hit_anchor_uuid
  | None, None -> true
  | _ -> false

let hit_test runtime x y exclude_card =
  let in_range value start size = value >= start && value <= start +. size in
  let column_frame column = Hashtbl.find_opt runtime.runtime_frames (frame_key "c:" column.Plugin_ui.column_uuid) in
  let chosen =
    Array.fold_left
      (fun best column ->
        match best, column_frame column with
        | Some _ , _ -> best
        | None, Some frame when in_range x frame.x frame.width -> Some column
        | _ -> best)
      None runtime.runtime_columns
  in
  let nearest =
    match chosen with
    | Some _ -> chosen
    | None ->
        Array.fold_left
          (fun best column ->
            match column_frame column with
            | None -> best
            | Some frame ->
                let center = frame.x +. (frame.width /. 2.) in
                let distance = Float.abs (x -. center) in
                (match best with
                 | Some (_, best_distance) when best_distance <= distance -> best
                 | _ -> Some (column, distance)))
          None runtime.runtime_columns
        |> Option.map fst
  in
  match nearest with
  | None -> None
  | Some column ->
      let cards = Array.to_list column.Plugin_ui.column_cards in
      let hit_card =
        List.fold_left
          (fun best card ->
            match best with
            | Some _ -> best
            | None -> (
                match composed_card_frame runtime column.column_uuid card.Plugin_ui.card_uuid with
                | Some frame when in_range y frame.y frame.height ->
                    Some (card, frame)
                | _ -> None))
          None cards
      in
      (match hit_card with
       | Some (card, frame) when card.Plugin_ui.card_uuid <> exclude_card ->
           let placement = if y < frame.y +. (frame.height /. 2.) then "before" else "after" in
           Some { hit_column_uuid = column.column_uuid; hit_placement = placement; hit_anchor_uuid = Some card.card_uuid }
       | Some _ -> None
       | None ->
           let last =
             List.fold_left
               (fun best card ->
                 if card.Plugin_ui.card_uuid = exclude_card then best
                 else match composed_card_frame runtime column.column_uuid card.card_uuid with
                   | Some frame when y > frame.y +. frame.height -> Some card
                   | _ -> best)
               None cards
           in
           (match last, cards with
            | Some card, _ ->
                Some { hit_column_uuid = column.column_uuid; hit_placement = "after"; hit_anchor_uuid = Some card.card_uuid }
            | None, first :: _ when first.Plugin_ui.card_uuid <> exclude_card ->
                Some { hit_column_uuid = column.column_uuid; hit_placement = "before"; hit_anchor_uuid = Some first.card_uuid }
            | _ ->
                Some { hit_column_uuid = column.column_uuid; hit_placement = "first"; hit_anchor_uuid = None }))

let kanban_event_args board card_uuid from_column_uuid =
  Json.Object
    [ "occurrenceId", Json.String board.Plugin_ui.occurrence_id
    ; "cardUuid", Json.String card_uuid
    ; "fromColumnUuid", Json.String from_column_uuid
    ; "revision", Json.Number (float_of_int board.Plugin_ui.revision) ]

let kanban_target_args board card_uuid from_column_uuid hit =
  Json.Object
    [ "occurrenceId", Json.String board.Plugin_ui.occurrence_id
    ; "cardUuid", Json.String card_uuid
    ; "fromColumnUuid", Json.String from_column_uuid
    ; "toColumnUuid", Json.String hit.hit_column_uuid
    ; "placement", Json.String hit.hit_placement
    ; "anchorUuid", (match hit.hit_anchor_uuid with Some uuid -> Json.String uuid | None -> Json.Null)
    ; "revision", Json.Number (float_of_int board.Plugin_ui.revision) ]

let render_kanban_board dispatch render_child dnd board =
  let open Plugin_ui in
  let optional_slot = function Some slot -> [ slot ] | None -> [] in
  let fire slots args = match slots with [] -> () | slot :: _ -> dispatch ~slot ~args in
  let column_padding = int_layout board.layout "columnPadding" (if dnd then 10 else 15) in
  let column_gap = int_layout board.layout "columnMargin" (int_layout board.layout "boardGap" 5) in
  let card_padding = int_layout board.layout "cardPadding" (int_layout board.layout "cardPaddingX" 8) in
  let card_gap = int_layout board.layout "cardGap" 7 in
  let column_width = max 120 (int_layout board.layout "columnWidth" board.card_width) in
  let runtime = if dnd then Some (kanban_runtime board) else None in
  let column_el kcolumn =
    let cards =
      Array.to_list kcolumn.column_cards
      |> List.map (fun card ->
           let body = render_child card.card_body in
           let base =
             column ~key:("kc-body-" ^ card.card_key) ~gap:0 ~padding:card_padding ~width:board.card_width
               ~background:(layout_color board.layout "cardBackground" "#ffffff")
               ~border_width:1 ~border_color:"var(--ls-border-color)"
               ~corner_radius:(int_layout board.layout "cardRadius" 3)
               [ body ]
           in
           match runtime with
           | None -> base
           | Some runtime ->
               let opacity = if board.active_card_uuid = Some card.card_uuid then 0.45 else 1. in
               let remember_frame frame = Hashtbl.replace runtime.runtime_frames (frame_key "k:" card.card_uuid) frame in
               let start_drag detail =
                 if detail.Lui_protocol.button = 0
                    && detail.target_class <> "plugin-inline-link"
                    && detail.target_class <> "tag plugin-inline-link"
                    && detail.target_class <> "page-ref plugin-inline-link"
                 then begin
                   match composed_card_frame runtime kcolumn.column_uuid card.card_uuid with
                   | Some frame ->
                       let center_x = frame.x +. (frame.width /. 2.) in
                       let center_y = frame.y +. (frame.height /. 2.) in
                       runtime.runtime_gesture <- Some
                         { gesture_card_uuid = card.card_uuid
                         ; gesture_from_column_uuid = kcolumn.column_uuid
                         ; gesture_start_x = detail.x
                         ; gesture_start_y = detail.y
                         ; gesture_origin_x = detail.x -. center_x
                         ; gesture_origin_y = detail.y -. center_y
                         ; gesture_active = false
                         ; gesture_target = None }
                   | None -> ()
                 end
               in
               let move_drag (detail : Lui_protocol.pointer_detail) =
                 match runtime.runtime_gesture with
                 | Some gesture when gesture.gesture_card_uuid = card.card_uuid ->
                     let dx = detail.x -. gesture.gesture_start_x in
                     let dy = detail.y -. gesture.gesture_start_y in
                     let distance = Float.sqrt ((dx *. dx) +. (dy *. dy)) in
                     if (not gesture.gesture_active) && distance >= 5. then begin
                       gesture.gesture_active <- true;
                       fire (optional_slot board.on_drag_start)
                         (kanban_event_args board card.card_uuid kcolumn.column_uuid)
                     end;
                     if gesture.gesture_active then begin
                       let x = detail.x -. gesture.gesture_origin_x in
                       let y = detail.y -. gesture.gesture_origin_y in
                       let hit = hit_test runtime x y card.card_uuid in
                       if not (same_hit hit gesture.gesture_target) then begin
                         gesture.gesture_target <- hit;
                         match hit with
                         | Some hit ->
                             fire (optional_slot board.on_drag_over)
                               (kanban_target_args board card.card_uuid kcolumn.column_uuid hit)
                         | None -> ()
                       end
                     end
                 | _ -> ()
               in
               let finish_drag (detail : Lui_protocol.pointer_detail) cancelled =
                 match runtime.runtime_gesture with
                 | Some gesture when gesture.gesture_card_uuid = card.card_uuid ->
                     if gesture.gesture_active then begin
                       if not cancelled then begin
                         let x = detail.x -. gesture.gesture_origin_x in
                         let y = detail.y -. gesture.gesture_origin_y in
                         let hit = match hit_test runtime x y card.card_uuid with Some hit -> Some hit | None -> gesture.gesture_target in
                         match hit with
                         | Some hit ->
                             fire (optional_slot board.on_drop)
                               (kanban_target_args board card.card_uuid kcolumn.column_uuid hit)
                         | None ->
                             fire (optional_slot board.on_drag_cancel)
                               (kanban_event_args board card.card_uuid kcolumn.column_uuid)
                       end
                       else
                         fire (optional_slot board.on_drag_cancel)
                           (kanban_event_args board card.card_uuid kcolumn.column_uuid)
                     end;
                     runtime.runtime_gesture <- None
                 | _ -> ()
               in
               box ~key:("kc-" ^ card.card_key) ~opacity ~pointer_capture:true
                 ~on_frame:remember_frame
                 ~on_pointer_down:start_drag
                 ~on_pointer_move:move_drag
                 ~on_pointer_up:(fun (detail : Lui_protocol.pointer_detail) -> finish_drag detail false)
                 ~on_pointer_cancel:(fun (detail : Lui_protocol.pointer_detail) -> finish_drag detail true)
                 [ base ])
    in
    let content =
      column ~key:("kb-cards-" ^ kcolumn.column_key) ~gap:card_gap ~padding:0
        (if cards = [] then [ spacer ~width:column_width ~height:24 [] ] else cards)
    in
    let shell =
      column ~key:("kb-col-" ^ kcolumn.column_key) ~gap:0 ~padding:column_padding ~width:(column_width + (2 * column_padding))
        ~background:(layout_color board.layout "columnBackground" (if dnd then "#ebecf0" else "#eeeeee"))
        ~corner_radius:(int_layout board.layout "columnRadius" 3)
        [ text ~key:"kb-title" ~font_weight:(int_layout board.layout "titleWeight" 700)
            ~foreground:(layout_color board.layout "titleColor" "var(--ls-primary-text-color)")
            ~font_size:(Printf.sprintf "%dpx" (int_layout board.layout "titleSize" 14))
            ~value:kcolumn.column_title []
        ; spacer ~height:(int_layout board.layout "headerPaddingBottom" 8) ~width:1 []
        ; content ]
    in
    match runtime with
    | None -> shell
    | Some runtime ->
        box ~key:("kb-col-frame-" ^ kcolumn.column_key)
          ~on_frame:(fun frame -> Hashtbl.replace runtime.runtime_frames (frame_key "c:" kcolumn.column_uuid) frame)
          [ shell ]
  in
  let columns = Array.to_list board.board_columns |> List.map column_el in
  let refresh =
    match board.on_refresh with
    | Some slot when board.refresh_label <> "" ->
        [ Ui_components.button ~key:"kb-refresh" ~text:board.refresh_label ~label:board.refresh_label
            ~variant:`outline ~on_press:(fun () -> dispatch ~slot ~args:Json.Null) [] ]
    | _ -> []
  in
  let body =
    if columns = [] then [ text ~key:"kb-empty" ~value:board.empty_text ~foreground:"var(--ls-secondary-text-color)" [] ]
    else [ scroll ~grow:1. ~min_width:0 [ row ~key:"kb-row" ~gap:column_gap ~cross:`start columns ] ]
  in
  column ~key:("kanban-" ^ board.occurrence_id) ~gap:4 ~padding:(int_layout board.layout "boardPadding" 0)
    ?max_width:board.board_max_width
    (refresh @ body)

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
      let grow, min_width, min_height = flex_fill (Array.exists subtree_has_canvas children) in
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
  | Column { gap; padding; cross; background; border_color; border_width; corner_radius; shadow; width; height; children } ->
      let grow, min_width, min_height = flex_fill (Array.exists subtree_has_canvas children) in
      with_panel_shadow shadow
        (column ~gap ~padding ?cross:(cross_align_of cross) ?background ?border_color
           ?border_width:(optional_positive border_width) ?corner_radius:(optional_positive corner_radius)
           ?width ?height ?grow ?min_width ?min_height
           (List.mapi (fun index child -> render_signaled dispatch tree_s (path @ [Child_index index]) child)
              (Array.to_list children)))
  | Row { gap; padding; cross; background; border_color; border_width; corner_radius; shadow; width; height; children } ->
      let grow, min_width, min_height = flex_fill (Array.exists subtree_has_canvas children) in
      with_panel_shadow shadow
        (row ~gap ~padding ?cross:(cross_align_of cross) ?background ?border_color
           ?border_width:(optional_positive border_width) ?corner_radius:(optional_positive corner_radius)
           ?width ?height ?grow ?min_width ?min_height
           (List.mapi (fun index child -> render_signaled dispatch tree_s (path @ [Child_index index]) child)
              (Array.to_list children)))
  | Grid { columns; gap; padding; children } ->
      let grow, min_width, min_height = flex_fill (Array.exists subtree_has_canvas children) in
      grid ~columns ~gap ~padding ?grow ?min_width ?min_height
        (List.mapi (fun index child -> render_signaled dispatch tree_s (path @ [Child_index index]) child)
           (Array.to_list children))
  | Scroll { child } ->
      let grow, min_width, min_height = flex_fill (subtree_has_canvas child) in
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
  | Rich_text { runs } ->
      render_inline_runs (render_signaled dispatch tree_s path) runs
  | Kanban_standard_board board ->
      render_kanban_board dispatch (fun child -> render_signaled dispatch tree_s path child) false board
  | Kanban_dnd_board board ->
      render_kanban_board dispatch (fun child -> render_signaled dispatch tree_s path child) true board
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
    | Column { gap; padding; cross; background; border_color; border_width; corner_radius; shadow; width; height; children } ->
        with_panel_shadow shadow
          (column ~gap ~padding ?cross:(cross_align_of cross) ?background ?border_color
             ?border_width:(optional_positive border_width) ?corner_radius:(optional_positive corner_radius)
             ?width ?height
             (List.map static (Array.to_list children)))
    | Row { gap; padding; cross; background; border_color; border_width; corner_radius; shadow; width; height; children } ->
        with_panel_shadow shadow
          (row ~gap ~padding ?cross:(cross_align_of cross) ?background ?border_color
             ?border_width:(optional_positive border_width) ?corner_radius:(optional_positive corner_radius)
             ?width ?height
             (List.map static (Array.to_list children)))
    | Grid { columns; gap; padding; children } ->
        grid ~columns ~gap ~padding (List.map static (Array.to_list children))
    | Scroll { child } -> scroll [static child]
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
    | Rich_text { runs } -> render_inline_runs static runs
    | Kanban_standard_board board -> render_kanban_board dispatch static false board
    | Kanban_dnd_board board -> render_kanban_board dispatch static true board
    | Block { uuid; editable } -> block_embed [] uuid editable
  in
  static node

let () = Plugin_renderer_hooks.render_tree_hook := (fun dispatch tree -> render dispatch tree)
