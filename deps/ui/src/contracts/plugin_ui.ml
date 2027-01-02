(* Declarative UI tree contract for portable plugin rendering regions.

   Plugins never touch pixels or the host component tree: they produce a
   typed tree of host-owned widgets as data, with events referenced by
   opaque callback identities routed back through the broker. The host
   renders the same tree natively on every platform (LUI on native/mobile,
   canvas-mapped LUI on web). Validation is total and closed: anything
   outside the vocabulary is a decode error, never a partial render. *)

type length =
  | Px of int
  | Fraction of float
  | Hug

type color = string (* semantic token name or #rrggbb/#rrggbbaa literal *)

type text_style = {
  size : float option;
  weight : int option; (* 100..900 *)
  line_height : float option; (* logical px *)
  color : color option;
  mono : bool;
  align : string option; (* "start" | "center" | "end" — default host start *)
  strikethrough : bool;
  max_lines : int option; (* 1..64 *)
  white_space : string option; (* "normal" | "nowrap" | "pre-wrap" *)
  ellipsis : bool;
}

type overlay_alignment =
  | Top_leading
  | Top
  | Top_trailing
  | Leading
  | Center
  | Trailing
  | Bottom_leading
  | Bottom
  | Bottom_trailing

(* Event targets are opaque callback slot references. Ownership is not
   part of the wire form: a tree arrives from exactly one plugin, so every
   callback in it belongs to that plugin by construction — the broker
   re-associates slots with the owning runtime when dispatching events. *)
type callback_ref = int

type action_tone = Accent | Danger | Warning | Info | Success
type button_variant = Default | Primary | Secondary | Outline | Ghost | Destructive | Toned of action_tone

type media_kind = Audio_media | Video_media

(* Named cursors are semantic host affordances, not CSS strings. Pencil is
   the drawing cursor used by pen surfaces; the host owns its concrete
   platform image and hotspot. *)
type canvas_cursor = Pencil_cursor
type container_cursor = [ `default | `pointer | `text ]

(* Path geometry is typed data. Plugins never supply SVG path strings:
   the host owns both the coordinate semantics and the concrete paint
   primitive on each platform. *)
type path_command =
  | Move_to of { x : float; y : float }
  | Line_to of { x : float; y : float }
  | Cubic_to of {
      x1 : float;
      y1 : float;
      x2 : float;
      y2 : float;
      x : float;
      y : float;
    }
  | Close

type paint_shape =
  | Shape_circle of {
      cx : float;
      cy : float;
      r : float;
      fill : color option;
      stroke : color option;
      stroke_width : float;
    }
  | Shape_rect of {
      x : float;
      y : float;
      width : float;
      height : float;
      radius : float;
      fill : color option;
      stroke : color option;
      stroke_width : float;
    }
  | Shape_line of {
      x1 : float;
      y1 : float;
      x2 : float;
      y2 : float;
      stroke : color;
      stroke_width : float;
    }
  | Shape_path of {
      commands : path_command array;
      fill : color option;
      stroke : color option;
      stroke_width : float;
    }

type navigation_item = { id : string; label : string; icon : string option }
type navigation_action = { action_label : string; action_icon : string; action_slot : callback_ref }
type navigation_kind = Shortcut_dock | Tab_list
type navigation = {
  kind : navigation_kind;
  items : navigation_item list;
  selected : string option;
  heading : string option;
  heading_actions : navigation_action list;
  empty_label : string option;
  on_select : callback_ref;
  on_close : callback_ref option;
  on_reorder : callback_ref option;
}

type select_option = {
  opt_value : string;
  opt_label : string;
  opt_icon : string option;
  opt_disabled : bool;
}

type popover_side = Popover_above | Popover_below | Popover_left | Popover_right
type popover_align = Popover_start | Popover_center | Popover_end
type split_sizing = Split_fraction of float | Split_first_width of int

type node =
  | Keyed of { key : string; child : node }
  | Text of { content : string; style : text_style }
  | Navigation of navigation
  | Button of {
      label : string;
      on_press : callback_ref;
      on_navigate : callback_ref option;
      navigation_target : bool;
      variant : button_variant;
      icon : string option;
      children : node array;
    }
  | Text_input of {
      search : bool;
      multiline : bool;
      value : string;
      placeholder : string;
      on_change : callback_ref;
      on_submit : callback_ref option;
    }
  | Checkbox of { checked : bool; label : string; on_toggle : callback_ref }
  | Date_picker of {
      value : string option;
      include_time : bool;
      on_pick : callback_ref;
      on_clear : callback_ref option;
    }
  | Select of {
      value : string option;
      placeholder : string;
      label : string option;
      disabled : bool;
      options : select_option array;
      on_change : callback_ref;
    }
  | Popover of {
      open_ : bool;
      side : popover_side;
      align : popover_align;
      offset : float;
      trigger : node;
      content : node;
      on_dismiss : callback_ref;
    }
  | Split of {
      sizing : split_sizing;
      gap : int;
      label : string option;
      first : node;
      second : node;
      on_resize : callback_ref option;
    }
  | Link of { label : string; url_target : string }
  | Image of {
      image_source : string;
      (* host-private loading policy filled in by the broker after it
         validates the source against the plugin's network capability;
         never part of the plugin wire form *)
      image_allow_private : bool;
      alt : string;
      width : int option;
      height : int option;
      min_width : int option;
      min_height : int option;
      max_width : int option;
      max_height : int option;
    }
    (* raster/vector image content. [image_source] is either an http(s)
       URL or asset:<path>, where path is confined to the open graph's
       asset store by the same validation as plugin asset reads. *)
  | Media of {
      media_kind : media_kind;
      media_source : string;
      (* host-private network policy filled in by the broker, same ownership
         and wire-contract rules as image_allow_private *)
      media_allow_private : bool;
      width : int option;
      height : int option;
    }
    (* embedded audio/video playback for remote media. The host owns the
       platform player, transport chrome and codec fallback behavior. *)
  | Math of { tex : string; display : bool; color : color option; font_size : float option }
    (* host-typeset KaTeX math; the host owns the platform rendering
       pipeline and falls back to source text when typesetting fails *)
  | Circle of {
      diameter : int;
      fill : color;
      stroke : color option;
      stroke_width : float;
    }
    (* vector circle primitive for color swatches, collapse affordances and
       other compact indicators; geometry is host-painted, never text *)
  | Slider of { value : float; label : string; on_change : callback_ref }
    (* normalized 0..1 scalar input; callers own any mapping into their
       domain units so the host control stays platform-native *)
  | Overlay of { alignment : overlay_alignment; children : node array }
    (* first child is the layout base; later children float above it
       without affecting layout. Aligned children choose their own edge or
       corner, others use the overlay's default alignment. *)
  | Aligned of { alignment : overlay_alignment; child : node }
  | Hoverable of { child : node; opacity : float; on_hover : callback_ref }
    (* pointer-enter/leave wrapper. Opacity is ordinary reactive tree data,
       so a plugin can implement hover-reveal without learning pointer
       coordinates or owning platform input state. *)
  | Column of { layout : string option;
      gap : int;
      padding : int;
      padding_horizontal : int option;
      padding_vertical : int option;
      main : string option;
      cross : string option;
      background : color option;
      border_color : color option;
      border_width : int;
      corner_radius : int;
      shadow : bool;
      hover_background : color option;
      hover_border_color : color option;
      hover_opacity : float option;
      pressed_background : color option;
      pressed_opacity : float option;
      cursor : container_cursor option;
      width : int option;
      min_width : int option;
      max_width : int option;
      height : int option;
      min_height : int option;
      max_height : int option;
      width_viewport : float option;
      height_viewport : float option;
      grow : float option;
      shrink : float option;
      flex_basis : int option;
      on_press : callback_ref option;
      on_context_menu : callback_ref option;
      children : node array;
    }
  | Row of {
      gap : int;
      padding : int;
      padding_horizontal : int option;
      padding_vertical : int option;
      main : string option;
      cross : string option;
      background : color option;
      border_color : color option;
      border_width : int;
      corner_radius : int;
      shadow : bool;
      hover_background : color option;
      hover_border_color : color option;
      hover_opacity : float option;
      pressed_background : color option;
      pressed_opacity : float option;
      cursor : container_cursor option;
      width : int option;
      min_width : int option;
      max_width : int option;
      height : int option;
      min_height : int option;
      max_height : int option;
      width_viewport : float option;
      height_viewport : float option;
      grow : float option;
      shrink : float option;
      flex_basis : int option;
      flex_wrap : bool;
      on_press : callback_ref option;
      on_context_menu : callback_ref option;
      children : node array;
    }
  | Grid of {
      columns : int;
      gap : int;
      padding : int;
      cross : string option;
      min_width : int option;
      min_height : int option;
      grow : float option;
      children : node array;
    }
  | Scroll of { child : node; viewport : ([ `Start | `End ] * int) option; orientation : scroll_orientation }
  | Divider
  | Spacer of { size : length }
  | Progress of { value : float } (* 0..1 *)
  | Block of { uuid : string; editable : bool }
    (* host-rendered outliner block embed: the plugin names a block by
       uuid, the host renders and edits it with the same machinery the
       panes use — plugins never reimplement block rendering *)
  | Rich_text of { runs : inline_run array }
  | Drop_target of drag_target
  | Drag_source of drag_source
  | Canvas of {
      children : canvas_child array;
      background : color option;
      offset_x : float;
      offset_y : float;
      scale : float;
      pan_enabled : bool;
      zoom_enabled : bool;
      cursor : canvas_cursor option;
      on_pointer : callback_ref option;
      on_wheel : callback_ref option;
      on_viewport : callback_ref option;
      on_measure : callback_ref option;
    }
    (* drawing surface with its own top-left-origin coordinate space.
       Every child is explicitly positioned; declarative subtrees and
       connector paths compose in document order. *)

and canvas_child =
  | Canvas_node of { key : string; x : float; y : float; measure : bool; child : node }
  | Canvas_path of {
      key : string;
      x : float;
      y : float;
      commands : path_command array;
      stroke : color;
      stroke_width : float;
    }
  | Canvas_layer of {
      key : string;
      x : float;
      y : float;
      shapes : paint_shape array;
    }

and scroll_orientation = Scroll_vertical | Scroll_horizontal

and drag_target = { target_key : string; target_group : string; target_child : node }

and drag_source = {
  source_key : string;
  source_group : string;
  activation_delay_ms : int;
  activation_tolerance_px : int;
  source_child : node;
  on_drag_start : callback_ref option;
  on_drag_over : callback_ref option;
  on_drop : callback_ref option;
  on_drag_cancel : callback_ref option;
}

(* Inline card content is data, not parsed markup: plugins cannot implement
   platform text measurement, hit-testing or internal navigation themselves.
   The host maps these runs onto its ordinary text/link/image primitives. *)
and inline_target =
  | Inline_external of string
  | Inline_page of string
  | Inline_block of string

and inline_run =
  | Inline_text of { text : string; bold : bool; italic : bool; strikethrough : bool; background : color option }
  | Inline_link of { text : string; badge : bool; target : inline_target }
  | Inline_image of { url : string; alt : string; width : int option; height : int option; allow_private : bool }

type error =
  | Not_an_object
  | Unknown_node_type of string
  | Unknown_keys of string list
  | Invalid_field of string
  | Invalid_callback
  | Invalid_color of string
  | Invalid_length
  | Invalid_url
  | Resource_limit

let error_name = function
  | Not_an_object -> "ui:not-an-object"
  | Unknown_node_type _ -> "ui:unknown-node-type"
  | Unknown_keys _ -> "ui:unknown-keys"
  | Invalid_field f -> "ui:invalid-" ^ f
  | Invalid_callback -> "ui:invalid-callback"
  | Invalid_color _ -> "ui:invalid-color"
  | Invalid_length -> "ui:invalid-length"
  | Invalid_url -> "ui:invalid-url"
  | Resource_limit -> "ui:resource-limit"

(* Authoritative depth/size caps for declarative UI trees: trees are userland
   data and a hostile plugin must not be able to stall the renderer. The wire
   layer carries matching ui_max_* headroom so valid trees up to these limits
   reach Plugin_ui.decode without premature truncation. *)
let max_depth = 64
let max_nodes = 4096
let max_string = Plugin_protocol.ui_max_string_bytes
let max_children = 512
let max_select_options = 256
let max_path_commands = 256
let max_layer_shapes = 2048
let max_paint_shapes = 8192
let max_paint_commands = 16384
let max_canvas_coordinate = 1e6

let semantic_colors =
  [ "background"; "foreground"
  ; "card"; "card-foreground"
  ; "popover"; "popover-foreground"
  ; "primary"; "primary-foreground"
  ; "secondary"; "secondary-foreground"
  ; "muted"; "muted-foreground"
  ; "accent"; "accent-foreground"
  ; "destructive"; "destructive-foreground"
  ; "success"; "success-foreground"
  ; "warning"; "warning-foreground"
  ; "error"; "error-foreground"
  ; "info"; "info-foreground"
  ; "surface"; "surface-foreground"
  ; "surface-raised"; "surface-raised-foreground"
  ; "border"; "input"; "ring"
  ]

module String_set = Set.Make (String)

let semantic_color_set = String_set.of_list semantic_colors

let is_hex_digit c =
  (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')

type decode_budget = {
  nodes : int ref;
  paint_shapes : int ref;
  paint_commands : int ref;
}

let valid_color s =
  let n = String.length s in
  if n = 0 then false
  else if s.[0] = '#' then
    (n = 7 || n = 9) && String.for_all is_hex_digit (String.sub s 1 (n - 1))
  else
    s = "transparent" || String_set.mem s semantic_color_set

let valid_url s =
  (String.starts_with ~prefix:"https://" s || String.starts_with ~prefix:"http://" s)
  && Plugin_protocol.fits_bytes 2048 s && not (String.exists (fun c -> c = ' ' || Char.code c < 32) s)

let valid_asset_segment segment =
  let n = String.length segment in
  n >= 1 && n <= 128 && segment <> "." && segment <> ".."
  && String.for_all (fun c ->
       (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
       || c = '-' || c = '_' || c = '.') segment

let valid_image_source s =
  if valid_url s then true
  else
    match String.split_on_char ':' s with
    | "asset" :: rest when rest <> [] ->
        let path = String.concat ":" rest in
        String.length path <= 512 && path.[0] <> '/'
        && List.for_all valid_asset_segment (String.split_on_char '/' path)
    | _ -> false

let valid_dimension = function
  | Json.Number n when Float.floor n = n && n >= 1. && n <= 4096. -> Some (int_of_float n)
  | _ -> None

let min_date_picker_year = 1000
let max_date_picker_year = 9999

let is_leap_year year =
  (year mod 4 = 0 && year mod 100 <> 0) || year mod 400 = 0

let days_in_month ~year ~month =
  match month with
  | 1 | 3 | 5 | 7 | 8 | 10 | 12 -> 31
  | 4 | 6 | 9 | 11 -> 30
  | 2 -> if is_leap_year year then 29 else 28
  | _ -> 0

let parse_digits s start len =
  if start < 0 || start + len > String.length s then None
  else
    let rec loop index acc =
      if index = start + len then Some acc
      else
        let c = s.[index] in
        if c >= '0' && c <= '9' then
          loop (index + 1) ((acc * 10) + (Char.code c - Char.code '0'))
        else None
    in
    loop start 0

let parse_date_picker_value ~include_time s =
  let len = String.length s in
  let parse_date () =
    if len >= 10 && s.[4] = '-' && s.[7] = '-' then
      match parse_digits s 0 4, parse_digits s 5 2, parse_digits s 8 2 with
      | Some year, Some month, Some day
        when year >= min_date_picker_year && year <= max_date_picker_year
             && month >= 1 && month <= 12
             && day >= 1 && day <= days_in_month ~year ~month ->
          Some (year, month, day)
      | _ -> None
    else None
  in
  if len = 10 then
    Option.map (fun (year, month, day) -> (year, month, day, 0, 0)) (parse_date ())
  else if include_time && len = 16 && s.[10] = 'T' && s.[13] = ':' then
    match parse_date (), parse_digits s 11 2, parse_digits s 14 2 with
    | Some (year, month, day), Some hour, Some minute
      when hour >= 0 && hour <= 23 && minute >= 0 && minute <= 59 ->
        Some (year, month, day, hour, minute)
    | _ -> None
  else None

let valid_date_picker_value ~include_time s =
  Option.is_some (parse_date_picker_value ~include_time s)

let overlay_alignment_of_string = function
  | "top-leading" -> Some Top_leading
  | "top" -> Some Top
  | "top-trailing" -> Some Top_trailing
  | "leading" -> Some Leading
  | "center" -> Some Center
  | "trailing" -> Some Trailing
  | "bottom-leading" -> Some Bottom_leading
  | "bottom" -> Some Bottom
  | "bottom-trailing" -> Some Bottom_trailing
  | _ -> None

let decode_alignment key obj =
  match List.assoc_opt key obj with
  | Some (Json.String value) -> (
      match overlay_alignment_of_string value with
      | Some alignment -> Ok alignment
      | None -> Error (Invalid_field key))
  | _ -> Error (Invalid_field key)

let decode_optional_alignment key default obj =
  match List.assoc_opt key obj with
  | None -> Ok default
  | Some _ -> decode_alignment key obj

let decode_number key obj =
  match List.assoc_opt key obj with
  | Some (Json.Number value) when value = value -> Ok value
  | _ -> Error (Invalid_field key)

let unknown_keys allowed obj =
  List.filter_map (fun (k, _) -> if List.mem k allowed then None else Some k) obj

let get_string key obj =
  match List.assoc_opt key obj with
  | Some (Json.String s) when Plugin_protocol.fits_bytes max_string s -> Some s
  | _ -> None

let valid_slot slot =
  slot >= 1. && slot < 1e15 && Float.floor slot = slot

let tone_name = function
  | Accent -> "accent" | Danger -> "danger" | Warning -> "warning"
  | Info -> "info" | Success -> "success"

let action_tone name =
  List.find_opt (fun tone -> tone_name tone = name) [Accent; Danger; Warning; Info; Success]

let get_callback key obj =
  match List.assoc_opt key obj with
  | None -> Ok None
  | Some (Json.Object _ as value) -> (
      match Json.get "slot" value with
      | Some (Json.Number slot) when valid_slot slot -> Ok (Some (int_of_float slot))
      | _ -> Error Invalid_callback)
  | Some _ -> Error Invalid_callback

let get_bool key default obj =
  match List.assoc_opt key obj with
  | None -> Ok default
  | Some (Json.Bool value) -> Ok value
  | Some _ -> Error (Invalid_field key)

let decode_length = function
  | Json.Number n when n >= 0. && n <= 100000. -> Ok (Px (int_of_float n))
  | Json.Object obj -> (
      match Json.get "fraction" (Json.Object obj) with
      | Some (Json.Number f) when f > 0. && f <= 64. -> Ok (Fraction f)
      | _ -> (
          match Json.get "hug" (Json.Object obj) with
          | Some (Json.Bool true) -> Ok Hug
          | _ -> Error Invalid_length))
  | Json.Null -> Ok Hug
  | _ -> Error Invalid_length

let valid_canvas_key s =
  s <> "" && Plugin_protocol.fits_bytes 128 s
  && not (String.exists (fun c -> Char.code c < 32 || Char.code c = 127) s)

let valid_canvas_coordinate n =
  n = n && abs_float n <= max_canvas_coordinate

let get_coordinate key obj =
  match List.assoc_opt key obj with
  | Some (Json.Number n) when valid_canvas_coordinate n -> Some n
  | _ -> None

let decode_path_command json =
  let coordinate key obj =
    match get_coordinate key obj with
    | Some value -> Ok value
    | None -> Error (Invalid_field key)
  in
  match json with
  | Json.Object obj -> (
      match Json.get "type" json with
      | Some (Json.String "move") -> (
          match unknown_keys [ "type"; "x"; "y" ] obj with
          | [] -> (
              match coordinate "x" obj, coordinate "y" obj with
              | Ok x, Ok y -> Ok (Move_to { x; y })
              | Error error, _ | _, Error error -> Error error)
          | extra -> Error (Unknown_keys extra))
      | Some (Json.String "line") -> (
          match unknown_keys [ "type"; "x"; "y" ] obj with
          | [] -> (
              match coordinate "x" obj, coordinate "y" obj with
              | Ok x, Ok y -> Ok (Line_to { x; y })
              | Error error, _ | _, Error error -> Error error)
          | extra -> Error (Unknown_keys extra))
      | Some (Json.String "cubic") -> (
          match unknown_keys [ "type"; "x1"; "y1"; "x2"; "y2"; "x"; "y" ] obj with
          | [] -> (
              match coordinate "x1" obj, coordinate "y1" obj,
                    coordinate "x2" obj, coordinate "y2" obj,
                    coordinate "x" obj, coordinate "y" obj with
              | Ok x1, Ok y1, Ok x2, Ok y2, Ok x, Ok y ->
                  Ok (Cubic_to { x1; y1; x2; y2; x; y })
              | _ -> Error (Invalid_field "commands"))
          | extra -> Error (Unknown_keys extra))
      | Some (Json.String "close") -> (
          match unknown_keys [ "type" ] obj with
          | [] -> Ok Close
          | extra -> Error (Unknown_keys extra))
      | _ -> Error (Invalid_field "commands"))
  | _ -> Error (Invalid_field "commands")

let decode_path_commands command_budget json =
  match json with
  | Json.Array items
    when Array.length items >= 1 && Array.length items <= max_path_commands -> (
      let rec loop index acc =
        if index = Array.length items then Ok (Array.of_list (List.rev acc))
        else if !command_budget <= 0 then Error Resource_limit
        else (
          command_budget := !command_budget - 1;
          match decode_path_command items.(index) with
          | Ok command -> loop (index + 1) (command :: acc)
          | Error error -> Error error)
      in
      match loop 0 [] with
      | Error error -> Error error
      | Ok commands -> (
          match commands.(0) with
          | Move_to _ -> Ok commands
          | _ -> Error (Invalid_field "commands")))
  | _ -> Error (Invalid_field "commands")

let decode_optional_coordinate key default obj =
  match List.assoc_opt key obj with
  | None -> Ok default
  | Some (Json.Number n) when valid_canvas_coordinate n -> Ok n
  | Some _ -> Error (Invalid_field key)

let decode_required_coordinate key obj =
  match get_coordinate key obj with
  | Some value -> Ok value
  | None -> Error (Invalid_field key)

let decode_positive_extent key obj =
  match List.assoc_opt key obj with
  | Some (Json.Number n) when n = n && n > 0. && n <= max_canvas_coordinate -> Ok n
  | _ -> Error (Invalid_field key)

let decode_non_negative_extent key default obj =
  match List.assoc_opt key obj with
  | None -> Ok default
  | Some (Json.Number n) when n = n && n >= 0. && n <= max_canvas_coordinate -> Ok n
  | Some _ -> Error (Invalid_field key)

let decode_optional_color key obj =
  match List.assoc_opt key obj with
  | None -> Ok None
  | Some (Json.String c) when valid_color c -> Ok (Some c)
  | Some (Json.String c) -> Error (Invalid_color c)
  | Some _ -> Error (Invalid_field key)

let decode_required_color key obj =
  match List.assoc_opt key obj with
  | Some (Json.String c) when valid_color c -> Ok c
  | Some (Json.String c) -> Error (Invalid_color c)
  | _ -> Error (Invalid_field key)

let decode_optional_stroke_width obj =
  match List.assoc_opt "strokeWidth" obj with
  | None -> Ok 1.
  | Some (Json.Number width) when width > 0. && width <= 64. -> Ok width
  | Some _ -> Error (Invalid_field "strokeWidth")

let decode_paint_shape budget json =
  let ( let* ) = Result.bind in
  let require_paint fill stroke =
    match fill, stroke with
    | None, None -> Error (Invalid_field "fill")
    | _ -> Ok ()
  in
  match json with
  | Json.Object obj -> (
      match Json.get "type" json with
      | Some (Json.String "circle") -> (
          match unknown_keys [ "type"; "cx"; "cy"; "r"; "fill"; "stroke"; "strokeWidth" ] obj with
          | [] ->
              let* cx = decode_required_coordinate "cx" obj in
              let* cy = decode_required_coordinate "cy" obj in
              let* r = decode_positive_extent "r" obj in
              let* fill = decode_optional_color "fill" obj in
              let* stroke = decode_optional_color "stroke" obj in
              let* () = require_paint fill stroke in
              let* stroke_width = decode_optional_stroke_width obj in
              Ok (Shape_circle { cx; cy; r; fill; stroke; stroke_width })
          | extra -> Error (Unknown_keys extra))
      | Some (Json.String "rect") -> (
          match unknown_keys [ "type"; "x"; "y"; "width"; "height"; "radius"; "fill"; "stroke"; "strokeWidth" ] obj with
          | [] ->
              let* x = decode_required_coordinate "x" obj in
              let* y = decode_required_coordinate "y" obj in
              let* width = decode_positive_extent "width" obj in
              let* height = decode_positive_extent "height" obj in
              let* radius = decode_non_negative_extent "radius" 0. obj in
              let* fill = decode_optional_color "fill" obj in
              let* stroke = decode_optional_color "stroke" obj in
              let* () = require_paint fill stroke in
              let* stroke_width = decode_optional_stroke_width obj in
              Ok (Shape_rect { x; y; width; height; radius; fill; stroke; stroke_width })
          | extra -> Error (Unknown_keys extra))
      | Some (Json.String "line") -> (
          match unknown_keys [ "type"; "x1"; "y1"; "x2"; "y2"; "stroke"; "strokeWidth" ] obj with
          | [] ->
              let* x1 = decode_required_coordinate "x1" obj in
              let* y1 = decode_required_coordinate "y1" obj in
              let* x2 = decode_required_coordinate "x2" obj in
              let* y2 = decode_required_coordinate "y2" obj in
              let* stroke = decode_required_color "stroke" obj in
              let* stroke_width = decode_optional_stroke_width obj in
              Ok (Shape_line { x1; y1; x2; y2; stroke; stroke_width })
          | extra -> Error (Unknown_keys extra))
      | Some (Json.String "path") -> (
          match unknown_keys [ "type"; "commands"; "fill"; "stroke"; "strokeWidth" ] obj with
          | [] ->
              let* commands_json =
                Option.to_result ~none:(Invalid_field "commands") (List.assoc_opt "commands" obj)
              in
              let* commands = decode_path_commands budget.paint_commands commands_json in
              let* fill = decode_optional_color "fill" obj in
              let* stroke = decode_optional_color "stroke" obj in
              let* () = require_paint fill stroke in
              let* stroke_width = decode_optional_stroke_width obj in
              Ok (Shape_path { commands; fill; stroke; stroke_width })
          | extra -> Error (Unknown_keys extra))
      | _ -> Error (Invalid_field "type"))
  | _ -> Error Not_an_object

let decode_paint_shapes budget json =
  match json with
  | Json.Array items ->
      let count = Array.length items in
      if count > max_layer_shapes || count > !(budget.paint_shapes) then Error Resource_limit
      else begin
        budget.paint_shapes := !(budget.paint_shapes) - count;
        let rec loop index acc =
          if index = count then Ok (Array.of_list (List.rev acc))
          else
            match decode_paint_shape budget items.(index) with
            | Ok shape -> loop (index + 1) (shape :: acc)
            | Error error -> Error error
        in
        loop 0 []
      end
  | _ -> Error (Invalid_field "shapes")

let navigation_icon name =
  name <> "" && String.length name <= 64 &&
  String.for_all (function 'a' .. 'z' | '0' .. '9' | '-' -> true | _ -> false) name

let decode_select_options budget obj =
  match List.assoc_opt "options" obj with
  | Some (Json.Array items) ->
      let n = Array.length items in
      if n > max_select_options || n > !budget then Error Resource_limit
      else begin
        budget := !budget - n;
        let seen = Hashtbl.create n in
        let rec loop index acc =
          if index = n then Ok (Array.of_list (List.rev acc))
          else
            match items.(index) with
            | Json.Object fields -> (
                match unknown_keys [ "value"; "label"; "icon"; "disabled" ] fields with
                | (_ :: _ as extra) -> Error (Unknown_keys extra)
                | [] -> (
                    let ( let* ) = Result.bind in
                    let* opt_disabled = get_bool "disabled" false fields in
                    let* opt_icon =
                      match List.assoc_opt "icon" fields with
                      | None -> Ok None
                      | Some (Json.String name) when navigation_icon name -> Ok (Some name)
                      | Some _ -> Error (Invalid_field "icon")
                    in
                    match get_string "value" fields, get_string "label" fields with
                    | Some opt_value, Some opt_label
                      when opt_value <> "" && opt_label <> ""
                           && Plugin_protocol.fits_bytes 256 opt_value
                           && not (Hashtbl.mem seen opt_value) ->
                        Hashtbl.add seen opt_value ();
                        loop (index + 1)
                          ({ opt_value; opt_label; opt_icon; opt_disabled } :: acc)
                    | _ -> Error (Invalid_field "options")))
            | _ -> Error (Invalid_field "options")
        in
        loop 0 []
      end
  | _ -> Error (Invalid_field "options")

let decode_navigation budget kind obj =
  let ( let* ) = Result.bind in
  let optional key fields =
    match List.assoc_opt key fields with
    | None -> Ok None
    | Some _ -> (match get_string key fields with
        | Some s -> Ok (Some s)
        | None -> Error (Invalid_field key))
  in
  let* on_select = get_callback "onSelect" obj in
  let* on_select = Option.to_result ~none:(Invalid_field "onSelect") on_select in
  let* on_close = get_callback "onClose" obj in
  let* on_reorder = get_callback "onReorder" obj in
  let* selected = optional "selected" obj in
  let* heading = optional "heading" obj in
  let* empty_label = optional "emptyLabel" obj in
  let* heading_actions = match List.assoc_opt "headingActions" obj, heading with
    | None, _ -> Ok []
    | Some (Json.Array actions), Some title when title <> "" && Array.length actions <= 3 ->
        let rec decode i acc =
          if i = Array.length actions then Ok (List.rev acc)
          else match actions.(i) with
            | Json.Object fields ->
                let* slot = get_callback "onPress" fields in
                (match unknown_keys ["icon"; "label"; "onPress"] fields,
                       get_string "icon" fields, get_string "label" fields, slot with
                 | [], Some action_icon, Some action_label, Some action_slot
                   when navigation_icon action_icon && action_label <> "" ->
                     decode (i + 1) ({action_icon; action_label; action_slot} :: acc)
                 | _ -> Error (Invalid_field "headingActions"))
            | _ -> Error (Invalid_field "headingActions") in
        decode 0 []
    | _ -> Error (Invalid_field "headingActions") in
  match List.assoc_opt "items" obj with
  | Some (Json.Array items) ->
      let n = Array.length items in
      if n > max_children || n > !(budget.nodes) then Error Resource_limit else begin
        budget.nodes := !(budget.nodes) - n;
        let seen = Hashtbl.create n in
        let rec loop index acc =
          if index = n then Ok (Navigation {kind; items = List.rev acc; selected;
            heading; heading_actions; empty_label; on_select; on_close; on_reorder})
          else match items.(index) with
          | Json.Object fields ->
              let* icon = optional "icon" fields in
              (match unknown_keys ["id"; "label"; "icon"] fields,
                     get_string "id" fields, get_string "label" fields with
               | (_ :: _ as keys), _, _ -> Error (Unknown_keys keys)
               | [], Some id, Some label when id <> "" && label <> ""
                   && Plugin_protocol.fits_bytes 256 id && not (Hashtbl.mem seen id) ->
                   (match icon with
                    | Some name when not (navigation_icon name) ->
                        Error (Invalid_field "icon")
                    | _ ->
                        Hashtbl.add seen id ();
                        loop (index + 1) ({id; label; icon} :: acc))
               | _ -> Error (Invalid_field "items"))
          | _ -> Error (Invalid_field "items")
        in loop 0 []
      end
  | _ -> Error (Invalid_field "items")

let node_key = function
  | Keyed { key; _ } -> Some key
  | Drop_target { target_key; _ } -> Some target_key
  | Drag_source { source_key; _ } -> Some source_key
  | _ -> None

let rec unwrap_keyed = function
  | Keyed { child; _ } -> unwrap_keyed child
  | node -> node

(* [with_budget] counts nodes against a shared budget reference so deeply
   nested or wide trees fail closed instead of consuming renderer memory *)
let rec decode_node budget depth json =
  if depth > max_depth then Error Resource_limit
  else if !(budget.nodes) <= 0 then Error Resource_limit
  else
    match json with
    | Json.Object obj -> (
        budget.nodes := !(budget.nodes) - 1;
        match Json.get "type" json with
        | Some (Json.String (("drop-target" | "drag-source") as kind)) ->
            decode_kind budget depth kind obj
        | Some (Json.String kind) -> (
            match List.assoc_opt "key" obj with
            | None -> decode_kind budget depth kind obj
            | Some (Json.String key) when valid_canvas_key key -> (
                let fields = List.filter (fun (field, _) -> field <> "key") obj in
                match decode_kind budget depth kind fields with
                | Ok child -> Ok (Keyed { key; child })
                | Error error -> Error error)
            | Some _ -> Error (Invalid_field "key"))
        | _ -> Error (Invalid_field "type"))
    | _ -> Error Not_an_object

and decode_children budget depth obj =
  match List.assoc_opt "children" obj with
  | Some (Json.Array items) ->
      let count = Array.length items in
      if count > max_children then Error Resource_limit
      else
        let seen_keys = Hashtbl.create (min 16 count) in
        let rec loop index acc =
          if index = count then Ok (Array.of_list (List.rev acc))
          else
            match decode_node budget (depth + 1) items.(index) with
            | Error error -> Error error
            | Ok node -> (
                match node_key node with
                | Some key ->
                    if Hashtbl.mem seen_keys key then Error (Invalid_field "key")
                    else (
                      Hashtbl.add seen_keys key ();
                      loop (index + 1) (node :: acc))
                | None -> loop (index + 1) (node :: acc))
        in
        loop 0 []
  | _ -> Error (Invalid_field "children")

and decode_children_opt budget depth obj =
  match List.assoc_opt "children" obj with
  | None -> Ok [||]
  | Some _ -> decode_children budget depth obj

and decode_canvas_child budget depth json =
  if !(budget.nodes) <= 0 then Error Resource_limit
  else
    match json with
    | Json.Object obj -> (
        budget.nodes := !(budget.nodes) - 1;
        let position () =
          match get_string "key" obj, get_coordinate "x" obj, get_coordinate "y" obj with
          | Some key, Some x, Some y when valid_canvas_key key -> Ok (key, x, y)
          | Some _, Some _, Some _ -> Error (Invalid_field "key")
          | None, _, _ -> Error (Invalid_field "key")
          | _, None, _ -> Error (Invalid_field "x")
          | _, _, None -> Error (Invalid_field "y")
        in
        match Json.get "type" json with
        | Some (Json.String "node") -> (
            match unknown_keys [ "type"; "key"; "x"; "y"; "measure"; "child" ] obj with
            | [] -> (
                match position (), get_bool "measure" false obj with
                | Error error, _ | _, Error error -> Error error
                | Ok (key, x, y), Ok measure -> (
                    match List.assoc_opt "child" obj with
                    | Some child_json -> (
                        match decode_node budget (depth + 1) child_json with
                        | Ok child -> Ok (Canvas_node { key; x; y; measure; child })
                        | Error error -> Error error)
                    | None -> Error (Invalid_field "child")))
            | extra -> Error (Unknown_keys extra))
        | Some (Json.String "path") -> (
            match unknown_keys [ "type"; "key"; "x"; "y"; "commands"; "stroke"; "strokeWidth" ] obj with
            | [] -> (
                match position () with
                | Error error -> Error error
                | Ok (key, x, y) -> (
                    match List.assoc_opt "commands" obj,
                          get_string "stroke" obj,
                          List.assoc_opt "strokeWidth" obj with
                    | Some commands_json, Some stroke, Some (Json.Number stroke_width)
                      when valid_color stroke && stroke_width > 0. && stroke_width <= 64. -> (
                        match decode_path_commands budget.nodes commands_json with
                        | Ok commands ->
                            Ok (Canvas_path { key; x; y; commands; stroke; stroke_width })
                        | Error error -> Error error)
                    | Some _, Some stroke, Some _
                      when not (valid_color stroke) -> Error (Invalid_color stroke)
                    | Some _, Some _, Some _ -> Error (Invalid_field "strokeWidth")
                    | Some _, None, _ -> Error (Invalid_field "stroke")
                    | None, _, _ -> Error (Invalid_field "commands")
                    | _, _, None -> Error (Invalid_field "strokeWidth")))
            | extra -> Error (Unknown_keys extra))
        | Some (Json.String "layer") -> (
            match unknown_keys [ "type"; "key"; "x"; "y"; "shapes" ] obj with
            | [] ->
                let ( let* ) = Result.bind in
                let* key =
                  match get_string "key" obj with
                  | Some key when valid_canvas_key key -> Ok key
                  | _ -> Error (Invalid_field "key")
                in
                let* x = decode_optional_coordinate "x" 0. obj in
                let* y = decode_optional_coordinate "y" 0. obj in
                let* shapes_json =
                  Option.to_result ~none:(Invalid_field "shapes") (List.assoc_opt "shapes" obj)
                in
                let* shapes = decode_paint_shapes budget shapes_json in
                Ok (Canvas_layer { key; x; y; shapes })
            | extra -> Error (Unknown_keys extra))
        | _ -> Error (Invalid_field "type"))
    | _ -> Error Not_an_object

and decode_canvas_children budget depth obj =
  match List.assoc_opt "children" obj with
  | Some (Json.Array items) ->
      if Array.length items > max_children then Error Resource_limit
      else
        let child_key = function
          | Canvas_node positioned -> positioned.key
          | Canvas_path path -> path.key
          | Canvas_layer layer -> layer.key
        in
        let seen = Hashtbl.create (Array.length items) in
        let rec loop index acc =
          if index = Array.length items then Ok (Array.of_list (List.rev acc))
          else
            match decode_canvas_child budget depth items.(index) with
            | Error error -> Error error
            | Ok child ->
                let key = child_key child in
                if Hashtbl.mem seen key then Error (Invalid_field "key")
                else begin
                  Hashtbl.add seen key ();
                  loop (index + 1) (child :: acc)
                end
        in
        loop 0 []
  | _ -> Error (Invalid_field "children")

and decode_inline_run json =
  let required key obj =
    match get_string key obj with
    | Some value when value <> "" -> Ok value
    | _ -> Error (Invalid_field key)
  in
  let optional_dimension key obj =
    match List.assoc_opt key obj with
    | None -> Ok None
    | Some value -> (
        match valid_dimension value with
        | Some value -> Ok (Some value)
        | None -> Error (Invalid_field key))
  in
  match json with
  | Json.Object obj -> (
      match Json.get "kind" json with
      | Some (Json.String "text") -> (
          match unknown_keys [ "kind"; "text"; "bold"; "italic"; "strikethrough"; "background" ] obj with
          | [] -> (
              let background =
                match List.assoc_opt "background" obj with
                | None -> Ok None
                | Some (Json.String value) when valid_color value -> Ok (Some value)
                | Some (Json.String value) -> Error (Invalid_color value)
                | Some _ -> Error (Invalid_field "background")
              in
              match get_string "text" obj, get_bool "strikethrough" false obj, background with
              | Some text, Ok strikethrough, Ok background ->
                  Ok (Inline_text {
                    text;
                    bold = (match List.assoc_opt "bold" obj with Some (Json.Bool value) -> value | _ -> false);
                    italic = (match List.assoc_opt "italic" obj with Some (Json.Bool value) -> value | _ -> false);
                    strikethrough;
                    background;
                  })
              | None, _, _ -> Error (Invalid_field "text")
              | _, Error error, _ | _, _, Error error -> Error error)
          | extra -> Error (Unknown_keys extra))
      | Some (Json.String "link") -> (
          match unknown_keys [ "kind"; "text"; "badge"; "target" ] obj with
          | [] -> (
              match required "text" obj, List.assoc_opt "target" obj with
              | Error error, _ -> Error error
              | _, None -> Error (Invalid_field "target")
              | Ok text, Some (Json.Object target_obj) -> (
                  let badge = match List.assoc_opt "badge" obj with Some (Json.Bool value) -> value | _ -> false in
                  match Json.get "kind" (Json.Object target_obj) with
                  | Some (Json.String "external") -> (
                      match unknown_keys [ "kind"; "url" ] target_obj, get_string "url" target_obj with
                      | [], Some url when valid_url url -> Ok (Inline_link { text; badge; target = Inline_external url })
                      | [], Some _ -> Error Invalid_url
                      | [], None -> Error (Invalid_field "url")
                      | extra, _ -> Error (Unknown_keys extra))
                  | Some (Json.String "page") -> (
                      match unknown_keys [ "kind"; "name" ] target_obj, get_string "name" target_obj with
                      | [], Some name when name <> "" -> Ok (Inline_link { text; badge; target = Inline_page name })
                      | [], _ -> Error (Invalid_field "name")
                      | extra, _ -> Error (Unknown_keys extra))
                  | Some (Json.String "block") -> (
                      match unknown_keys [ "kind"; "uuid" ] target_obj, get_string "uuid" target_obj with
                      | [], Some uuid when uuid <> "" -> Ok (Inline_link { text; badge; target = Inline_block uuid })
                      | [], _ -> Error (Invalid_field "uuid")
                      | extra, _ -> Error (Unknown_keys extra))
                  | _ -> Error (Invalid_field "target"))
              | Ok _, Some _ -> Error (Invalid_field "target"))
          | extra -> Error (Unknown_keys extra))
      | Some (Json.String "image") -> (
          match unknown_keys [ "kind"; "url"; "alt"; "width"; "height" ] obj with
          | [] -> (
              match get_string "url" obj, optional_dimension "width" obj, optional_dimension "height" obj with
              | Some url, Ok width, Ok height when valid_image_source url ->
                  Ok (Inline_image { url; alt = (match get_string "alt" obj with Some alt -> alt | None -> ""); width; height; allow_private = false })
              | Some _, Error error, _ | Some _, _, Error error -> Error error
              | Some _, _, _ -> Error Invalid_url
              | None, _, _ -> Error (Invalid_field "url"))
          | extra -> Error (Unknown_keys extra))
      | _ -> Error (Invalid_field "kind"))
  | _ -> Error Not_an_object

and decode_inline_runs json =
  match json with
  | Json.Array items when Array.length items <= max_children ->
      let rec loop index acc =
        if index = Array.length items then Ok (Array.of_list (List.rev acc))
        else match decode_inline_run items.(index) with
          | Ok run -> loop (index + 1) (run :: acc)
          | Error error -> Error error
      in
      loop 0 []
  | Json.Array _ -> Error Resource_limit
  | _ -> Error (Invalid_field "runs")

and decode_kind budget depth kind obj =
  let ( let* ) = Result.bind in
  let bounded_int key maximum default =
    match List.assoc_opt key obj with
    | None -> Ok default
    | Some (Json.Number value)
      when Float.is_finite value && Float.floor value = value && value >= 0. && value <= float_of_int maximum ->
        Ok (int_of_float value)
    | Some _ -> Error (Invalid_field key)
  in
  let optional_bounded_int key maximum =
    match List.assoc_opt key obj with
    | None -> Ok None
    | Some (Json.Number value)
      when Float.is_finite value && Float.floor value = value && value >= 0. && value <= float_of_int maximum ->
        Ok (Some (int_of_float value))
    | Some _ -> Error (Invalid_field key)
  in
  let optional_bounded_float key maximum =
    match List.assoc_opt key obj with
    | None -> Ok None
    | Some (Json.Number value) when Float.is_finite value && value >= 0. && value <= maximum ->
        Ok (Some value)
    | Some _ -> Error (Invalid_field key)
  in
  let optional_cross () =
    match List.assoc_opt "cross" obj with
    | None -> Ok None
    | Some (Json.String ("start" | "center" | "end" | "stretch" as value)) -> Ok (Some value)
    | Some _ -> Error (Invalid_field "cross")
  in
  let background_of () =
    match List.assoc_opt "background" obj with
    | None -> Ok None
    | Some (Json.String color) when valid_color color -> Ok (Some color)
    | Some (Json.String color) -> Error (Invalid_color color)
    | Some _ -> Error (Invalid_field "background")
  in
  let finish allowed node_result =
    match unknown_keys ("type" :: allowed) obj with
    | [] -> node_result
    | extra -> Error (Unknown_keys extra)
  in
  match kind with
  | "text" ->
      finish [ "content"; "size"; "weight"; "lineHeight"; "color"; "mono"; "align";
               "strikethrough"; "maxLines"; "whiteSpace"; "ellipsis" ]
        (match get_string "content" obj with
         | None -> Error (Invalid_field "content")
         | Some content ->
             let* color =
               match List.assoc_opt "color" obj with
               | None -> Ok None
               | Some (Json.String c) when valid_color c -> Ok (Some c)
               | Some (Json.String c) -> Error (Invalid_color c)
               | Some _ -> Error (Invalid_field "color")
             in
             let* strikethrough = get_bool "strikethrough" false obj in
             let* ellipsis = get_bool "ellipsis" false obj in
             let* max_lines =
               match List.assoc_opt "maxLines" obj with
               | None -> Ok None
               | Some (Json.Number n)
                 when Float.is_finite n && Float.floor n = n && n >= 1. && n <= 64. ->
                   Ok (Some (int_of_float n))
               | Some _ -> Error (Invalid_field "maxLines")
             in
             let* white_space =
               match List.assoc_opt "whiteSpace" obj with
               | None -> Ok None
               | Some (Json.String ("normal" | "nowrap" | "pre-wrap" as value)) -> Ok (Some value)
               | Some _ -> Error (Invalid_field "whiteSpace")
             in
             let style =
               {
                 size = (match List.assoc_opt "size" obj with Some (Json.Number n) -> Some n | _ -> None);
                 weight = (match List.assoc_opt "weight" obj with Some (Json.Number n) -> Some (int_of_float n) | _ -> None);
                 line_height = (match List.assoc_opt "lineHeight" obj with Some (Json.Number n) when n > 0. && n <= 512. -> Some n | _ -> None);
                 color;
                 mono = (match List.assoc_opt "mono" obj with Some (Json.Bool b) -> b | _ -> false);
                 align = (match List.assoc_opt "align" obj with
                   | Some (Json.String ("start" | "center" | "end" as a)) -> Some a
                   | _ -> None);
                 strikethrough;
                 max_lines;
                 white_space;
                 ellipsis;
               }
             in
             Ok (Text { content; style }))
  | "shortcut-dock" ->
      finish ["items"; "onSelect"] (decode_navigation budget Shortcut_dock obj)
  | "tab-list" ->
      finish ["items"; "onSelect"; "selected"; "heading"; "headingActions"; "emptyLabel"; "onClose"; "onReorder"]
        (decode_navigation budget Tab_list obj)
  | "button" ->
      finish [ "label"; "onPress"; "onNavigate"; "navigationTarget"; "variant"; "icon"; "children" ]
        (match get_string "label" obj, get_callback "onPress" obj with
         | Some label, Ok (Some on_press) -> (
             let ( let* ) = Result.bind in
             let* on_navigate = get_callback "onNavigate" obj in
             let* navigation_target = get_bool "navigationTarget" false obj in
             let variant = match List.assoc_opt "variant" obj with
               | None -> Some Default
               | Some (Json.String "default") -> Some Default
               | Some (Json.String "primary") -> Some Primary
               | Some (Json.String "secondary") -> Some Secondary
               | Some (Json.String "outline") -> Some Outline
               | Some (Json.String "ghost") -> Some Ghost
               | Some (Json.String "destructive") -> Some Destructive
               | Some (Json.String name) -> Option.map (fun tone -> Toned tone) (action_tone name)
               | Some _ -> None
             in
             let icon = match List.assoc_opt "icon" obj with
               | None -> Some None
               | Some (Json.String name)
                 when String.length name <= 64
                   && String.for_all (function 'a' .. 'z' | '0' .. '9' | '-' -> true | _ -> false) name ->
                   Some (Some name)
               | Some _ -> None
             in
             match variant, icon, decode_children_opt budget depth obj with
             | Some variant, Some icon, Ok children ->
                 Ok (Button { label; on_press; on_navigate; navigation_target; variant; icon; children })
             | Some _, Some _, Error error -> Error error
             | _ -> Error (Invalid_field "variant"))
         | Some _, Ok None -> Error (Invalid_field "onPress")
         | Some _, Error error -> Error error
         | None, _ -> Error (Invalid_field "label"))
  | "grid" ->
      finish [ "columns"; "gap"; "padding"; "cross"; "minWidth"; "minHeight"; "grow"; "children" ]
        (let* children = decode_children budget depth obj in
         let columns = (match List.assoc_opt "columns" obj with
           | Some (Json.Number n) when Float.is_finite n && Float.floor n = n -> int_of_float n
           | _ -> 0) in
         if columns < 1 || columns > 24 then Error (Invalid_field "columns")
         else
           let* cross = optional_cross () in
           let* min_width = optional_bounded_int "minWidth" 4096 in
           let* min_height = optional_bounded_int "minHeight" 4096 in
           let* grow = optional_bounded_float "grow" 16. in
           let gap = (match List.assoc_opt "gap" obj with Some (Json.Number n) -> int_of_float n | _ -> 0) in
           let padding = (match List.assoc_opt "padding" obj with Some (Json.Number n) -> int_of_float n | _ -> 0) in
           Ok (Grid { columns; gap; padding; cross; min_width; min_height; grow; children }))
  | "circle" ->
      finish [ "diameter"; "fill"; "stroke"; "strokeWidth" ]
        (match valid_dimension (match List.assoc_opt "diameter" obj with Some value -> value | None -> Json.Null),
               get_string "fill" obj,
               List.assoc_opt "stroke" obj,
               List.assoc_opt "strokeWidth" obj with
         | Some diameter, Some fill, stroke_json, width_json
           when valid_color fill && diameter <= 512 -> (
             let stroke =
               match stroke_json with
               | None -> Ok None
               | Some (Json.String color) when valid_color color -> Ok (Some color)
               | Some (Json.String color) -> Error (Invalid_color color)
               | Some _ -> Error (Invalid_field "stroke")
             in
             let stroke_width =
               match width_json with
               | None -> Ok 1.
               | Some (Json.Number width) when width > 0. && width <= 64. -> Ok width
               | Some _ -> Error (Invalid_field "strokeWidth")
             in
             match stroke, stroke_width with
             | Ok stroke, Ok stroke_width -> Ok (Circle { diameter; fill; stroke; stroke_width })
             | Error error, _ | _, Error error -> Error error)
         | None, _, _, _ -> Error (Invalid_field "diameter")
         | _, None, _, _ -> Error (Invalid_field "fill")
         | _, Some fill, _, _ when not (valid_color fill) -> Error (Invalid_color fill)
         | _ -> Error (Invalid_field "circle"))
  | "slider" ->
      finish [ "value"; "label"; "onChange" ]
        (match decode_number "value" obj, get_string "label" obj, get_callback "onChange" obj with
         | Ok value, Some label, Ok (Some on_change) when value >= 0. && value <= 1. ->
             Ok (Slider { value; label; on_change })
         | Ok _, Some _, Ok (Some _) -> Error (Invalid_field "value")
         | Ok _, Some _, Ok None -> Error (Invalid_field "onChange")
         | Error error, _, _ | _, _, Error error -> Error error
         | _, None, _ -> Error (Invalid_field "label"))
  | "overlay" ->
      finish [ "alignment"; "children" ]
        (match decode_optional_alignment "alignment" Center obj, decode_children budget depth obj with
         | Ok alignment, Ok children when Array.length children > 0 ->
             Ok (Overlay { alignment; children })
         | Ok _, Ok _ -> Error (Invalid_field "children")
         | Error error, _ | _, Error error -> Error error)
  | "align" ->
      finish [ "alignment"; "child" ]
        (match decode_alignment "alignment" obj, List.assoc_opt "child" obj with
         | Ok alignment, Some child_json -> (
             match decode_node budget (depth + 1) child_json with
             | Ok child -> Ok (Aligned { alignment; child })
             | Error error -> Error error)
         | Ok _, None -> Error (Invalid_field "child")
         | Error error, _ -> Error error)
  | "hoverable" ->
      finish [ "child"; "opacity"; "onHover" ]
        (match List.assoc_opt "child" obj, get_callback "onHover" obj with
         | Some child_json, Ok (Some on_hover) -> (
             let opacity =
               match List.assoc_opt "opacity" obj with
               | None -> Ok 1.
               | Some (Json.Number value) when value >= 0. && value <= 1. -> Ok value
               | Some _ -> Error (Invalid_field "opacity")
             in
             match opacity, decode_node budget (depth + 1) child_json with
             | Ok opacity, Ok child -> Ok (Hoverable { child; opacity; on_hover })
             | Error error, _ | _, Error error -> Error error)
         | Some _, Ok None -> Error (Invalid_field "onHover")
         | Some _, Error error -> Error error
         | None, _ -> Error (Invalid_field "child"))
  | "column" | "row" ->
      let allowed =
        [ "gap"; "padding"; "paddingHorizontal"; "paddingVertical"; "main"; "cross";
          "background"; "borderColor"; "borderWidth"; "cornerRadius"; "shadow";
          "hoverBackground"; "hoverBorderColor"; "hoverOpacity";
          "pressedBackground"; "pressedOpacity"; "cursor";
          "width"; "minWidth"; "maxWidth"; "height"; "minHeight"; "maxHeight";
          "widthViewport"; "heightViewport"; "grow"; "shrink"; "flexBasis";
          "onPress"; "onContextMenu"; "children" ]
        @ if kind = "row" then [ "flexWrap" ] else [ "layout" ]
      in
      finish allowed
        (let optional_viewport key =
           match List.assoc_opt key obj with
           | None -> Ok None
           | Some (Json.Number value) when Float.is_finite value && value > 0. && value <= 1. ->
               Ok (Some value)
           | Some _ -> Error (Invalid_field key)
         in
         let optional_color key =
           match List.assoc_opt key obj with
           | None -> Ok None
           | Some (Json.String color) when valid_color color -> Ok (Some color)
           | Some (Json.String color) -> Error (Invalid_color color)
           | Some _ -> Error (Invalid_field key)
         in
         let optional_opacity key =
           match List.assoc_opt key obj with
           | None -> Ok None
           | Some (Json.Number value) when Float.is_finite value && value >= 0. && value <= 1. ->
               Ok (Some value)
           | Some _ -> Error (Invalid_field key)
         in
         let optional_cursor () =
           match List.assoc_opt "cursor" obj with
           | None -> Ok None
           | Some (Json.String "default") -> Ok (Some `default)
           | Some (Json.String "pointer") -> Ok (Some `pointer)
           | Some (Json.String "text") -> Ok (Some `text)
           | Some _ -> Error (Invalid_field "cursor")
         in
         let dimension key =
           match List.assoc_opt key obj with
           | None -> Ok None
           | Some value -> (
               match valid_dimension value with
               | Some value -> Ok (Some value)
               | None -> Error (Invalid_field key))
         in
         let* children = decode_children budget depth obj in
         let* background = background_of () in
         let* border_width = bounded_int "borderWidth" 64 0 in
         let* corner_radius = bounded_int "cornerRadius" 128 0 in
         let* shadow = get_bool "shadow" false obj in
         let* grow = optional_bounded_float "grow" 16. in
         let* shrink = optional_bounded_float "shrink" 16. in
         let* flex_basis = optional_bounded_int "flexBasis" 4096 in
         let* padding_horizontal = optional_bounded_int "paddingHorizontal" 512 in
         let* padding_vertical = optional_bounded_int "paddingVertical" 512 in
         let* main =
           match List.assoc_opt "main" obj with
           | None -> Ok None
           | Some (Json.String ("start" | "center" | "end" | "space-between" as value)) -> Ok (Some value)
           | Some _ -> Error (Invalid_field "main")
         in
         let* cross = optional_cross () in
         let* width_viewport = optional_viewport "widthViewport" in
         let* height_viewport = optional_viewport "heightViewport" in
         let* flex_wrap = if kind = "row" then get_bool "flexWrap" false obj else Ok false in
         let* width = dimension "width" in
         let* min_width = optional_bounded_int "minWidth" 4096 in
         let* max_width = dimension "maxWidth" in
         let* height = dimension "height" in
         let* min_height = optional_bounded_int "minHeight" 4096 in
         let* max_height = optional_bounded_int "maxHeight" 4096 in
         let gap = (match List.assoc_opt "gap" obj with Some (Json.Number n) -> int_of_float n | _ -> 0) in
         let padding = (match List.assoc_opt "padding" obj with Some (Json.Number n) -> int_of_float n | _ -> 0) in
         let* border_color =
           match List.assoc_opt "borderColor" obj with
           | None -> Ok None
           | Some (Json.String color) when valid_color color -> Ok (Some color)
           | Some (Json.String color) -> Error (Invalid_color color)
           | Some _ -> Error (Invalid_field "borderColor")
         in
         let* on_press = get_callback "onPress" obj in
         let* on_context_menu = get_callback "onContextMenu" obj in
         let* hover_background = optional_color "hoverBackground" in
         let* hover_border_color = optional_color "hoverBorderColor" in
         let* hover_opacity = optional_opacity "hoverOpacity" in
         let* pressed_background = optional_color "pressedBackground" in
         let* pressed_opacity = optional_opacity "pressedOpacity" in
         let* cursor = optional_cursor () in
         if kind = "column" then
           let* layout =
             match List.assoc_opt "layout" obj with
             | None -> Ok None
             | Some (Json.String key) when Plugin_protocol.valid_surface_key key -> Ok (Some key)
             | _ -> Error (Invalid_field "layout")
           in
           Ok (Column { layout; gap; padding; padding_horizontal; padding_vertical; main; cross; background;
                        border_color; border_width; corner_radius; shadow;
                        hover_background; hover_border_color; hover_opacity;
                        pressed_background; pressed_opacity; cursor;
                        width; min_width; max_width; height; min_height; max_height;
                        width_viewport; height_viewport; grow; shrink; flex_basis; on_press; on_context_menu; children })
         else
           Ok (Row { gap; padding; padding_horizontal; padding_vertical; main; cross; background;
                     border_color; border_width; corner_radius; shadow;
                     hover_background; hover_border_color; hover_opacity;
                     pressed_background; pressed_opacity; cursor;
                     width; min_width; max_width; height; min_height; max_height;
                     width_viewport; height_viewport; grow; shrink; flex_basis; flex_wrap; on_press; on_context_menu; children }))
  | "divider" -> finish [] (Ok Divider)
  | "spacer" ->
      finish [ "size" ]
        (match List.assoc_opt "size" obj with
         | Some v -> (
             match decode_length v with
             | Ok size -> Ok (Spacer { size })
             | Error error -> Error error)
         | None -> Ok (Spacer { size = Hug }))
  | "scroll" ->
      finish [ "child"; "orientation"; "anchor"; "resetToken" ]
        (match List.assoc_opt "child" obj with
         | Some child -> (
             match decode_node budget (depth + 1) child with
             | Ok node -> (
                 let viewport = List.assoc_opt "anchor" obj, List.assoc_opt "resetToken" obj in
                 match List.assoc_opt "orientation" obj, viewport with
                 | (None | Some (Json.String "vertical")), (None, None) ->
                     Ok (Scroll { child = node; orientation = Scroll_vertical; viewport = None })
                 | Some (Json.String "horizontal"), (None, None) ->
                     Ok (Scroll { child = node; orientation = Scroll_horizontal; viewport = None })
                 | (None | Some (Json.String "vertical")),
                   (Some (Json.String (("start" | "end") as anchor)), Some (Json.Number n))
                   when Float.is_integer n && n >= 0. && n <= 2147483647. ->
                     Ok (Scroll { child = node; orientation = Scroll_vertical; viewport = Some ((if anchor = "end" then `End else `Start), int_of_float n) })
                 | _, (None, None) -> Error (Invalid_field "orientation")
                 | _, _ -> Error (Invalid_field "viewport"))
             | Error error -> Error error)
         | None -> Error (Invalid_field "child"))
  | "text-input" | "search-field" ->
      let fields = [ "value"; "placeholder"; "onChange"; "onSubmit" ] in
      finish (if kind = "text-input" then "multiline" :: fields else fields)
        (let ( let* ) = Result.bind in
         let* multiline = get_bool "multiline" false obj in
         match get_callback "onChange" obj, get_callback "onSubmit" obj with
         | Ok (Some on_change), Ok on_submit ->
             Ok (Text_input {
               search = kind = "search-field"; multiline;
               value = (match get_string "value" obj with Some v -> v | None -> "");
               placeholder = (match get_string "placeholder" obj with Some v -> v | None -> "");
               on_change; on_submit })
         | Ok None, _ -> Error (Invalid_field "onChange")
         | Error error, _ | _, Error error -> Error error)
  | "checkbox" ->
      finish [ "checked"; "label"; "onToggle" ]
        (match get_string "label" obj, get_callback "onToggle" obj with
         | Some label, Ok (Some on_toggle) ->
             Ok (Checkbox {
               checked = (match List.assoc_opt "checked" obj with Some (Json.Bool b) -> b | _ -> false);
               label; on_toggle })
         | Some _, Ok None -> Error (Invalid_field "onToggle")
         | Some _, Error error -> Error error
         | None, _ -> Error (Invalid_field "label"))
  | "date-picker" ->
      finish [ "value"; "includeTime"; "onPick"; "onClear" ]
        (let ( let* ) = Result.bind in
         let* include_time = get_bool "includeTime" false obj in
         let* value =
           match List.assoc_opt "value" obj with
           | None | Some Json.Null -> Ok None
           | Some (Json.String s) when valid_date_picker_value ~include_time s -> Ok (Some s)
           | Some _ -> Error (Invalid_field "value")
         in
         let* on_pick = get_callback "onPick" obj in
         let* on_pick = Option.to_result ~none:(Invalid_field "onPick") on_pick in
         let* on_clear = get_callback "onClear" obj in
         Ok (Date_picker { value; include_time; on_pick; on_clear }))
  | "select" ->
      finish [ "value"; "placeholder"; "label"; "disabled"; "options"; "onChange" ]
        (let ( let* ) = Result.bind in
         let* on_change = get_callback "onChange" obj in
         let* on_change = Option.to_result ~none:(Invalid_field "onChange") on_change in
         let* value =
           match List.assoc_opt "value" obj with
           | None | Some Json.Null -> Ok None
           | Some (Json.String s) when Plugin_protocol.fits_bytes max_string s -> Ok (Some s)
           | Some _ -> Error (Invalid_field "value")
         in
         let* placeholder =
           match List.assoc_opt "placeholder" obj with
           | None -> Ok ""
           | Some (Json.String s) when Plugin_protocol.fits_bytes max_string s -> Ok s
           | Some _ -> Error (Invalid_field "placeholder")
         in
         let* label =
           match List.assoc_opt "label" obj with
           | None | Some Json.Null -> Ok None
           | Some (Json.String s) when Plugin_protocol.fits_bytes max_string s -> Ok (Some s)
           | Some _ -> Error (Invalid_field "label")
         in
         let* disabled = get_bool "disabled" false obj in
         let* options = decode_select_options budget.nodes obj in
         Ok (Select { value; placeholder; label; disabled; options; on_change }))
  | "popover" ->
      finish [ "open"; "side"; "align"; "offset"; "trigger"; "content"; "onDismiss" ]
        (let ( let* ) = Result.bind in
         let* open_ =
           match List.assoc_opt "open" obj with
           | Some (Json.Bool value) -> Ok value
           | _ -> Error (Invalid_field "open")
         in
         let* side =
           match List.assoc_opt "side" obj with
           | None -> Ok Popover_below
           | Some (Json.String "above") -> Ok Popover_above
           | Some (Json.String "below") -> Ok Popover_below
           | Some (Json.String "left") -> Ok Popover_left
           | Some (Json.String "right") -> Ok Popover_right
           | Some _ -> Error (Invalid_field "side")
         in
         let* align =
           match List.assoc_opt "align" obj with
           | None -> Ok Popover_start
           | Some (Json.String "start") -> Ok Popover_start
           | Some (Json.String "center") -> Ok Popover_center
           | Some (Json.String "end") -> Ok Popover_end
           | Some _ -> Error (Invalid_field "align")
         in
         let* offset =
           match List.assoc_opt "offset" obj with
           | None -> Ok 4.
           | Some (Json.Number value)
             when Float.is_finite value && value >= 0. && value <= 64. -> Ok value
           | Some _ -> Error (Invalid_field "offset")
         in
         let* on_dismiss = get_callback "onDismiss" obj in
         let* on_dismiss = Option.to_result ~none:(Invalid_field "onDismiss") on_dismiss in
         let* trigger =
           match List.assoc_opt "trigger" obj with
           | Some trigger_json -> decode_node budget (depth + 1) trigger_json
           | None -> Error (Invalid_field "trigger")
         in
         let* content =
           match List.assoc_opt "content" obj with
           | Some content_json -> decode_node budget (depth + 1) content_json
           | None -> Error (Invalid_field "content")
         in
         Ok (Popover { open_; side; align; offset; trigger; content; on_dismiss }))
  | "split" ->
      finish [ "fraction"; "firstWidth"; "gap"; "label"; "first"; "second"; "onResize" ]
        (let ( let* ) = Result.bind in
         let* sizing =
           match List.assoc_opt "fraction" obj, List.assoc_opt "firstWidth" obj with
           | Some _, Some _ -> Error (Invalid_field "fraction")
           | Some (Json.Number value), None
             when Float.is_finite value && value >= 0.05 && value <= 0.95 ->
               Ok (Split_fraction value)
           | Some _, None -> Error (Invalid_field "fraction")
           | None, Some (Json.Number value)
             when Float.is_finite value && Float.floor value = value
                  && value >= 40. && value <= 4096. ->
               Ok (Split_first_width (int_of_float value))
           | None, Some _ -> Error (Invalid_field "firstWidth")
           | None, None -> Ok (Split_fraction 0.5)
         in
         let* gap = bounded_int "gap" 64 4 in
         let* label =
           match List.assoc_opt "label" obj with
           | None | Some Json.Null -> Ok None
           | Some (Json.String s) when Plugin_protocol.fits_bytes max_string s -> Ok (Some s)
           | Some _ -> Error (Invalid_field "label")
         in
         let* on_resize = get_callback "onResize" obj in
         let* first =
           match List.assoc_opt "first" obj with
           | Some first_json -> decode_node budget (depth + 1) first_json
           | None -> Error (Invalid_field "first")
         in
         let* second =
           match List.assoc_opt "second" obj with
           | Some second_json -> decode_node budget (depth + 1) second_json
           | None -> Error (Invalid_field "second")
         in
         Ok (Split { sizing; gap; label; first; second; on_resize }))
  | "link" ->
      finish [ "label"; "url" ]
        (match get_string "label" obj, get_string "url" obj with
         | Some label, Some url_target ->
             if valid_url url_target then Ok (Link { label; url_target })
             else Error Invalid_url
         | Some _, None -> Error (Invalid_field "url")
         | None, _ -> Error (Invalid_field "label"))
  | "image" ->
      let dimension key =
        match List.assoc_opt key obj with
        | None -> Ok None
        | Some value -> (
            match valid_dimension value with
            | Some value -> Ok (Some value)
            | None -> Error (Invalid_field key))
      in
      finish [ "url"; "alt"; "width"; "height"; "minWidth"; "minHeight"; "maxWidth"; "maxHeight" ]
        (match get_string "url" obj, dimension "width", dimension "height",
               dimension "minWidth", dimension "minHeight", dimension "maxWidth", dimension "maxHeight" with
         | Some image_source, Ok width, Ok height, Ok min_width, Ok min_height, Ok max_width, Ok max_height
           when valid_image_source image_source ->
             let alt = match get_string "alt" obj with Some alt -> alt | None -> "" in
             Ok (Image { image_source; image_allow_private = false; alt; width; height; min_width; min_height; max_width; max_height })
         | Some _, Error error, _, _, _, _, _ | Some _, _, Error error, _, _, _, _
         | Some _, _, _, Error error, _, _, _ | Some _, _, _, _, Error error, _, _
         | Some _, _, _, _, _, Error error, _ | Some _, _, _, _, _, _, Error error -> Error error
         | Some source, _, _, _, _, _, _ when not (valid_image_source source) -> Error Invalid_url
         | None, _, _, _, _, _, _ -> Error (Invalid_field "url")
         | _ -> Error (Invalid_field "image"))
  | "media" ->
      let dimension key =
        match List.assoc_opt key obj with
        | None -> Ok None
        | Some value -> (
            match valid_dimension value with
            | Some value -> Ok (Some value)
            | None -> Error (Invalid_field key))
      in
      finish [ "kind"; "url"; "width"; "height" ]
        (match get_string "kind" obj, get_string "url" obj, dimension "width", dimension "height" with
         | Some kind, Some media_source, Ok width, Ok height
           when (kind = "audio" || kind = "video") && valid_url media_source ->
             Ok (Media {
               media_kind = (if kind = "audio" then Audio_media else Video_media);
               media_source; media_allow_private = false; width; height })
         | Some ("audio" | "video"), Some _, Error error, _ | Some ("audio" | "video"), Some _, _, Error error -> Error error
         | Some ("audio" | "video"), Some source, _, _ when not (valid_url source) -> Error Invalid_url
         | Some ("audio" | "video"), None, _, _ -> Error (Invalid_field "url")
         | Some _, _, _, _ -> Error (Invalid_field "kind")
         | None, _, _, _ -> Error (Invalid_field "kind"))
  | "math" ->
      finish [ "tex"; "display"; "color"; "fontSize" ]
        (match get_string "tex" obj with
         | Some tex when String.length tex > 0 ->
             let color = match List.assoc_opt "color" obj with
               | None -> Ok None
               | Some (Json.String value) when valid_color value -> Ok (Some value)
               | Some (Json.String value) -> Error (Invalid_color value)
               | Some _ -> Error (Invalid_field "color") in
             let font_size = match List.assoc_opt "fontSize" obj with
               | None -> Ok None
               | Some (Json.Number value) when Float.is_finite value && value >= 4. && value <= 256. -> Ok (Some value)
               | Some _ -> Error (Invalid_field "fontSize") in
             (match color, font_size with
              | Ok color, Ok font_size ->
                  Ok (Math { tex; display = (match List.assoc_opt "display" obj with Some (Json.Bool value) -> value | _ -> false); color; font_size })
              | Error error, _ | _, Error error -> Error error)
         | Some _ | None -> Error (Invalid_field "tex"))
  | "progress" ->
      finish [ "value" ]
        (match List.assoc_opt "value" obj with
         | Some (Json.Number v) when v >= 0. && v <= 1. -> Ok (Progress { value = v })
         | _ -> Error (Invalid_field "value"))
  | "block" ->
      finish [ "uuid"; "editable" ]
        (match get_string "uuid" obj with
         | Some uuid when String.length uuid = 36 ->
             Ok (Block {
               uuid;
               editable = (match List.assoc_opt "editable" obj with
                 | Some (Json.Bool b) -> b | None -> true | _ -> false) })
         | Some _ -> Error (Invalid_field "uuid")
         | None -> Error (Invalid_field "uuid"))
  | "rich-text" ->
      finish [ "runs" ]
        (match List.assoc_opt "runs" obj with
         | Some runs_json -> (
             match decode_inline_runs runs_json with
             | Ok runs -> Ok (Rich_text { runs })
             | Error error -> Error error)
         | None -> Error (Invalid_field "runs"))
  | "drop-target" ->
      finish [ "key"; "group"; "child" ]
        (match get_string "key" obj, get_string "group" obj, List.assoc_opt "child" obj with
         | Some target_key, Some target_group, Some child_json
           when valid_canvas_key target_key && valid_canvas_key target_group -> (
             match decode_node budget (depth + 1) child_json with
             | Ok child -> Ok (Drop_target { target_key; target_group; target_child = child })
             | Error error -> Error error)
         | Some _, Some _, Some _ -> Error (Invalid_field "key")
         | None, _, _ -> Error (Invalid_field "key")
         | _, None, _ -> Error (Invalid_field "group")
         | _, _, None -> Error (Invalid_field "child"))
  | "drag-source" ->
      finish [ "key"; "group"; "activationDelayMs"; "activationTolerancePx"; "child";
               "onDragStart"; "onDragOver"; "onDrop"; "onDragCancel" ]
        (let ( >>= ) result next = match result with Ok value -> next value | Error error -> Error error in
         let required_key key =
           match get_string key obj with
           | Some value when valid_canvas_key value -> Ok value
           | Some _ | None -> Error (Invalid_field key)
         in
         required_key "key" >>= fun source_key ->
         required_key "group" >>= fun source_group ->
         bounded_int "activationDelayMs" 1000 0 >>= fun activation_delay_ms ->
         bounded_int "activationTolerancePx" 128 0 >>= fun activation_tolerance_px ->
         get_callback "onDragStart" obj >>= fun on_drag_start ->
         get_callback "onDragOver" obj >>= fun on_drag_over ->
         get_callback "onDrop" obj >>= fun on_drop ->
         get_callback "onDragCancel" obj >>= fun on_drag_cancel ->
         match List.assoc_opt "child" obj with
         | None -> Error (Invalid_field "child")
         | Some child_json -> (
             match decode_node budget (depth + 1) child_json with
             | Ok child ->
                 Ok (Drag_source { source_key; source_group; activation_delay_ms; activation_tolerance_px;
                                   source_child = child; on_drag_start; on_drag_over; on_drop; on_drag_cancel })
             | Error error -> Error error))
  | "canvas" ->
      let viewport_number key default validate =
        match List.assoc_opt key obj with
        | None -> Ok default
        | Some (Json.Number value) when validate value -> Ok value
        | Some _ -> Error (Invalid_field key)
      in
      let cursor_result =
        match List.assoc_opt "cursor" obj with
        | None -> Ok None
        | Some (Json.String "pencil") -> Ok (Some Pencil_cursor)
        | Some _ -> Error (Invalid_field "cursor")
      in
      finish [ "children"; "background"; "offsetX"; "offsetY"; "scale"; "panEnabled"; "zoomEnabled"; "cursor"; "onPointer"; "onWheel"; "onViewport"; "onMeasure" ]
        (let ( >>= ) result next = match result with Ok value -> next value | Error error -> Error error in
         get_callback "onViewport" obj >>= fun on_viewport ->
         get_callback "onPointer" obj >>= fun on_pointer ->
         get_callback "onWheel" obj >>= fun on_wheel ->
         get_callback "onMeasure" obj >>= fun on_measure ->
         decode_canvas_children budget depth obj >>= fun children ->
         background_of () >>= fun background ->
         viewport_number "offsetX" 0. valid_canvas_coordinate >>= fun offset_x ->
         viewport_number "offsetY" 0. valid_canvas_coordinate >>= fun offset_y ->
         viewport_number "scale" 1. (fun value -> value >= 0.05 && value <= 32.) >>= fun scale ->
         get_bool "panEnabled" true obj >>= fun pan_enabled ->
         get_bool "zoomEnabled" false obj >>= fun zoom_enabled ->
         cursor_result >>= fun cursor ->
         Ok (Canvas { children; background; offset_x; offset_y; scale; pan_enabled; zoom_enabled; cursor; on_pointer; on_wheel; on_viewport; on_measure }))
  | _ -> Error (Unknown_node_type kind)

let decode json =
  let budget =
    { nodes = ref max_nodes
    ; paint_shapes = ref max_paint_shapes
    ; paint_commands = ref max_paint_commands }
  in
  decode_node budget 0 json

(* every callback slot referenced anywhere in the tree — the broker uses
   this to validate slots and the host to dispatch events *)
let rec callbacks node =
  let option_callbacks = function Some slot -> [ slot ] | None -> [] in
  match node with
  | Keyed { child; _ } -> callbacks child
  | Text _ | Divider | Spacer _ | Progress _ | Link _ | Image _ | Media _ | Math _ | Block _ | Circle _ | Rich_text _ -> []
  | Drop_target target -> callbacks target.target_child
  | Drag_source source ->
      option_callbacks source.on_drag_start
      @ option_callbacks source.on_drag_over
      @ option_callbacks source.on_drop
      @ option_callbacks source.on_drag_cancel
      @ callbacks source.source_child
  | Navigation nav ->
      nav.on_select :: (option_callbacks nav.on_close @ option_callbacks nav.on_reorder
        @ List.map (fun action -> action.action_slot) nav.heading_actions)
  | Button button -> button.on_press :: Option.to_list button.on_navigate
  | Slider slider -> [ slider.on_change ]
  | Text_input input ->
      input.on_change :: (match input.on_submit with Some s -> [ s ] | None -> [])
  | Checkbox checkbox -> [ checkbox.on_toggle ]
  | Date_picker picker -> picker.on_pick :: option_callbacks picker.on_clear
  | Select select -> [ select.on_change ]
  | Popover popover ->
      popover.on_dismiss :: (callbacks popover.trigger @ callbacks popover.content)
  | Split split ->
      option_callbacks split.on_resize @ callbacks split.first @ callbacks split.second
  | Column column ->
      option_callbacks column.on_press
      @ option_callbacks column.on_context_menu
      @ List.concat_map callbacks (Array.to_list column.children)
  | Row row ->
      option_callbacks row.on_press
      @ option_callbacks row.on_context_menu
      @ List.concat_map callbacks (Array.to_list row.children)
  | Grid grid -> List.concat_map callbacks (Array.to_list grid.children)
  | Overlay overlay -> List.concat_map callbacks (Array.to_list overlay.children)
  | Aligned aligned -> callbacks aligned.child
  | Hoverable hoverable -> hoverable.on_hover :: callbacks hoverable.child
  | Scroll scroll -> callbacks scroll.child
  | Canvas canvas ->
      let child_callbacks = function
        | Canvas_node positioned -> callbacks positioned.child
        | Canvas_path _ | Canvas_layer _ -> []
      in
      (match canvas.on_pointer with Some slot -> [ slot ] | None -> [])
      @ (match canvas.on_wheel with Some slot -> [ slot ] | None -> [])
      @ (match canvas.on_viewport with Some slot -> [ slot ] | None -> [])
      @ (match canvas.on_measure with Some slot -> [ slot ] | None -> [])
      @ List.concat_map child_callbacks (Array.to_list canvas.children)
