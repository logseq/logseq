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

type button_variant = Default | Primary | Outline | Ghost | Destructive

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

type node =
  | Text of { content : string; style : text_style }
  | Button of {
      label : string;
      on_press : callback_ref;
      variant : button_variant;
      icon : string option;
      children : node array;
    }
  | Text_input of {
      value : string;
      placeholder : string;
      on_change : callback_ref;
      on_submit : callback_ref option;
    }
  | Checkbox of { checked : bool; label : string; on_toggle : callback_ref }
  | Link of { label : string; url_target : string }
  | Image of {
      image_source : string;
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
  | Column of {
      gap : int;
      padding : int;
      cross : string option;
      background : color option;
      border_color : color option;
      border_width : int;
      corner_radius : int;
      shadow : bool;
      width : int option;
      height : int option;
      children : node array;
    }
  | Row of {
      gap : int;
      padding : int;
      cross : string option;
      background : color option;
      border_color : color option;
      border_width : int;
      corner_radius : int;
      shadow : bool;
      width : int option;
      height : int option;
      children : node array;
    }
  | Grid of { columns : int; gap : int; padding : int; children : node array }
  | Scroll of { child : node }
  | Divider
  | Spacer of { size : length }
  | Progress of { value : float } (* 0..1 *)
  | Block of { uuid : string; editable : bool }
    (* host-rendered outliner block embed: the plugin names a block by
       uuid, the host renders and edits it with the same machinery the
       sidebar uses — plugins never reimplement block rendering *)
  | Rich_text of { runs : inline_run array }
  | Kanban_standard_board of kanban_board
  | Kanban_dnd_board of kanban_board
  | Canvas of {
      children : canvas_child array;
      background : color option;
      offset_x : float;
      offset_y : float;
      scale : float;
      pan_enabled : bool;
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

(* Inline card content is data, not parsed markup: plugins cannot implement
   platform text measurement, hit-testing or internal navigation themselves.
   The host maps these runs onto its ordinary text/link/image primitives. *)
and inline_target =
  | Inline_external of string
  | Inline_page of string
  | Inline_block of string

and inline_run =
  | Inline_text of { text : string; bold : bool; italic : bool }
  | Inline_link of { text : string; badge : bool; target : inline_target }
  | Inline_image of { url : string; alt : string; width : int option; height : int option }

and kanban_card = {
  card_key : string;
  card_uuid : string;
  card_body : node;
  card_raw_content : string option;
  card_preview_label : string option;
}

and kanban_column = {
  column_key : string;
  column_uuid : string;
  column_title : string;
  column_cards : kanban_card array;
}

and kanban_drop_target = {
  drop_column_uuid : string;
  drop_placement : string;
  drop_anchor_uuid : string option;
}

(* Kanban boards are a host input/geometry primitive, not a styling backdoor:
   the data names outliner identities and semantic drag intent while the host
   owns measurement, scrolling, pointer capture and target calculation. The
   opaque layout object is the plugin-supplied parity metric bundle; the
   decoder bounds it like all tree data and the renderer uses the fixed host
   interpretation rather than treating it as CSS. *)
and kanban_board = {
  occurrence_id : string;
  source_block_uuid : string;
  revision : int;
  board_mode : string;
  board_columns : kanban_column array;
  card_width : int;
  board_max_width : int option;
  layout : Json.t;
  empty_text : string;
  refresh_label : string;
  on_refresh : callback_ref option;
  active_card_uuid : string option;
  current_drop_target : kanban_drop_target option;
  on_drag_start : callback_ref option;
  on_drag_over : callback_ref option;
  on_drop : callback_ref option;
  on_drag_cancel : callback_ref option;
}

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

(* depth/size caps match the bridge message budgets: trees are userland
   data and a hostile plugin must not be able to stall the renderer *)
let max_depth = 64
let max_nodes = 4096
let max_string = 64 * 1024
let max_children = 512
let max_path_commands = 256
let max_canvas_coordinate = 1e6

let valid_color s =
  let n = String.length s in
  if n = 0 then false
  else if s.[0] = '#' then
    (n = 7 || n = 9) &&
    String.for_all (fun c ->
      (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F'))
      (String.sub s 1 (n - 1))
  else
    (* semantic token names: lowercase letters, digits, '-', must start alpha *)
    n <= 64 && s.[0] >= 'a' && s.[0] <= 'z' &&
    String.for_all (fun c -> (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c = '-') s

let valid_url s =
  (String.starts_with ~prefix:"https://" s || String.starts_with ~prefix:"http://" s)
  && String.length s <= 2048 && not (String.exists (fun c -> c = ' ' || Char.code c < 32) s)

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

let keys obj = List.map fst obj

let unknown_keys allowed obj =
  List.filter_map (fun (k, _) -> if List.mem k allowed then None else Some k) obj

let get_string key obj =
  match List.assoc_opt key obj with
  | Some (Json.String s) when String.length s <= max_string -> Some s
  | _ -> None

let valid_slot slot =
  slot >= 1. && slot < 1e15 && Float.floor slot = slot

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
  let n = String.length s in
  n > 0 && n <= 128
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
      | _ -> Error (Invalid_field "commands"))
  | _ -> Error (Invalid_field "commands")

let decode_path_commands budget json =
  match json with
  | Json.Array items
    when Array.length items >= 1 && Array.length items <= max_path_commands -> (
      let rec loop index acc =
        if index = Array.length items then Ok (Array.of_list (List.rev acc))
        else if !budget <= 0 then Error Resource_limit
        else (
          budget := !budget - 1;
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

(* [with_budget] counts nodes against a shared budget reference so deeply
   nested or wide trees fail closed instead of consuming renderer memory *)
let rec decode_node budget depth json =
  if depth > max_depth then Error Resource_limit
  else if !budget <= 0 then Error Resource_limit
  else
    match json with
    | Json.Object obj -> (
        budget := !budget - 1;
        match Json.get "type" json with
        | Some (Json.String kind) -> decode_kind budget depth kind obj
        | _ -> Error (Invalid_field "type"))
    | _ -> Error Not_an_object

and decode_children budget depth obj =
  match List.assoc_opt "children" obj with
  | Some (Json.Array items) ->
      if Array.length items > max_children then Error Resource_limit
      else
        let out = ref (Ok [||]) in
        let acc = ref [] in
        Array.iter
          (fun child ->
            match !out with
            | Error _ -> ()
            | Ok _ -> (
                match decode_node budget (depth + 1) child with
                | Ok node -> acc := node :: !acc
                | Error error -> out := Error error))
          items;
        ignore out;
        (match !out with
         | Error error -> Error error
         | Ok _ -> Ok (Array.of_list (List.rev !acc)))
  | _ -> Error (Invalid_field "children")

and decode_children_opt budget depth obj =
  match List.assoc_opt "children" obj with
  | None -> Ok [||]
  | Some _ -> decode_children budget depth obj

and decode_canvas_child budget depth json =
  if !budget <= 0 then Error Resource_limit
  else
    match json with
    | Json.Object obj -> (
        budget := !budget - 1;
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
                        match decode_path_commands budget commands_json with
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
        in
        let rec loop index acc keys =
          if index = Array.length items then Ok (Array.of_list (List.rev acc))
          else
            match decode_canvas_child budget depth items.(index) with
            | Error error -> Error error
            | Ok child ->
                let key = child_key child in
                if List.mem key keys then Error (Invalid_field "key")
                else loop (index + 1) (child :: acc) (key :: keys)
        in
        loop 0 [] []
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
          match unknown_keys [ "kind"; "text"; "bold"; "italic" ] obj with
          | [] -> (
              match get_string "text" obj with
              | Some text ->
                  Ok (Inline_text {
                    text;
                    bold = (match List.assoc_opt "bold" obj with Some (Json.Bool value) -> value | _ -> false);
                    italic = (match List.assoc_opt "italic" obj with Some (Json.Bool value) -> value | _ -> false);
                  })
              | None -> Error (Invalid_field "text"))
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
                  Ok (Inline_image { url; alt = (match get_string "alt" obj with Some alt -> alt | None -> ""); width; height })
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

and decode_kanban_card budget depth json =
  if !budget <= 0 then Error Resource_limit
  else
    match json with
    | Json.Object obj -> (
        budget := !budget - 1;
        let required key =
          match get_string key obj with
          | Some value when value <> "" -> Ok value
          | _ -> Error (Invalid_field key)
        in
        let optional key =
          match get_string key obj with
          | Some value -> Some value
          | None -> None
        in
        match unknown_keys [ "key"; "uuid"; "body"; "rawContent"; "previewLabel" ] obj with
        | [] -> (
            match required "key", required "uuid", List.assoc_opt "body" obj with
            | Ok card_key, Ok card_uuid, Some body_json -> (
                match decode_node budget (depth + 1) body_json with
                | Ok card_body ->
                    Ok { card_key; card_uuid; card_body;
                         card_raw_content = optional "rawContent";
                         card_preview_label = optional "previewLabel" }
                | Error error -> Error error)
            | Error error, _, _ | _, Error error, _ -> Error error
            | _, _, None -> Error (Invalid_field "body"))
        | extra -> Error (Unknown_keys extra))
    | _ -> Error Not_an_object

and decode_kanban_column budget depth json =
  if !budget <= 0 then Error Resource_limit
  else
    match json with
    | Json.Object obj -> (
        budget := !budget - 1;
        let required key =
          match get_string key obj with
          | Some value -> Ok value
          | None -> Error (Invalid_field key)
        in
        match unknown_keys [ "key"; "uuid"; "title"; "cards" ] obj with
        | [] -> (
            match required "key", required "uuid", required "title", List.assoc_opt "cards" obj with
            | Ok column_key, Ok column_uuid, Ok column_title, Some (Json.Array cards)
              when Array.length cards <= max_children ->
                let rec loop index acc =
                  if index = Array.length cards then Ok (Array.of_list (List.rev acc))
                  else match decode_kanban_card budget (depth + 1) cards.(index) with
                    | Ok card -> loop (index + 1) (card :: acc)
                    | Error error -> Error error
                in
                (match loop 0 [] with
                 | Ok column_cards -> Ok { column_key; column_uuid; column_title; column_cards }
                 | Error error -> Error error)
            | Ok _, Ok _, Ok _, Some (Json.Array _) -> Error Resource_limit
            | Error error, _, _, _ | _, Error error, _, _ | _, _, Error error, _ -> Error error
            | _, _, _, _ -> Error (Invalid_field "cards"))
        | extra -> Error (Unknown_keys extra))
    | _ -> Error Not_an_object

and decode_kanban_columns budget depth obj =
  match List.assoc_opt "columns" obj with
  | Some (Json.Array columns) when Array.length columns <= max_children ->
      let rec loop index acc =
        if index = Array.length columns then Ok (Array.of_list (List.rev acc))
        else match decode_kanban_column budget (depth + 1) columns.(index) with
          | Ok column -> loop (index + 1) (column :: acc)
          | Error error -> Error error
      in
      loop 0 []
  | Some (Json.Array _) -> Error Resource_limit
  | _ -> Error (Invalid_field "columns")

and decode_drop_target json =
  match json with
  | Json.Null -> Ok None
  | Json.Object obj -> (
      let required key =
        match get_string key obj with
        | Some value when value <> "" -> Ok value
        | _ -> Error (Invalid_field key)
      in
      match unknown_keys [ "columnUuid"; "placement"; "anchorUuid" ] obj with
      | [] -> (
          match required "columnUuid", required "placement" with
          | Ok drop_column_uuid, Ok drop_placement
            when List.mem drop_placement [ "first"; "before"; "after" ] ->
              Ok (Some { drop_column_uuid; drop_placement;
                         drop_anchor_uuid = (match get_string "anchorUuid" obj with Some value when value <> "" -> Some value | _ -> None) })
          | Ok _, Ok _ -> Error (Invalid_field "placement")
          | Error error, _ | _, Error error -> Error error)
      | extra -> Error (Unknown_keys extra))
  | _ -> Error (Invalid_field "dropTarget")

and decode_kanban_board budget depth dnd obj =
  let ( >>= ) result next = match result with Ok value -> next value | Error error -> Error error in
  let required key =
    match get_string key obj with
    | Some value when value <> "" -> Ok value
    | _ -> Error (Invalid_field key)
  in
  let integer key default maximum =
    match List.assoc_opt key obj with
    | None -> Ok default
    | Some (Json.Number value)
      when Float.is_finite value && Float.floor value = value && value >= 0. && value <= float_of_int maximum ->
        Ok (int_of_float value)
    | Some _ -> Error (Invalid_field key)
  in
  let optional_string key =
    match List.assoc_opt key obj with
    | None | Some Json.Null -> Ok None
    | Some (Json.String value) when value <> "" -> Ok (Some value)
    | Some _ -> Error (Invalid_field key)
  in
  let callback key required =
    match get_callback key obj with
    | Ok (Some slot) -> Ok (Some slot)
    | Ok None when required -> Error (Invalid_field key)
    | Ok None -> Ok None
    | Error error -> Error error
  in
  let layout =
    match List.assoc_opt "layout" obj with
    | Some (Json.Object _ as value) -> Ok value
    | _ -> Error (Invalid_field "layout")
  in
  let drop_target =
    match List.assoc_opt "dropTarget" obj with
    | None -> Ok None
    | Some value -> decode_drop_target value
  in
  required "occurrenceId" >>= fun occurrence_id ->
  required "sourceBlockUuid" >>= fun source_block_uuid ->
  integer "revision" 0 1000000000 >>= fun revision ->
  decode_kanban_columns budget depth obj >>= fun board_columns ->
  integer "cardWidth" 250 4096 >>= fun card_width ->
  integer "boardMaxWidth" 0 100000 >>= fun board_max_width ->
  layout >>= fun layout ->
  optional_string "activeCardUuid" >>= fun active_card_uuid ->
  drop_target >>= fun current_drop_target ->
  callback "onRefresh" false >>= fun on_refresh ->
  callback "onDragStart" dnd >>= fun on_drag_start ->
  callback "onDragOver" dnd >>= fun on_drag_over ->
  callback "onDrop" dnd >>= fun on_drop ->
  callback "onDragCancel" dnd >>= fun on_drag_cancel ->
  let board_max_width = match board_max_width with 0 -> None | value -> Some value in
  Ok { occurrence_id; source_block_uuid; revision;
       board_mode = (match get_string "mode" obj with Some value -> value | None -> if dnd then "dnd" else "data");
       board_columns; card_width; board_max_width; layout;
       empty_text = (match get_string "emptyText" obj with Some value -> value | None -> "");
       refresh_label = (match get_string "refreshLabel" obj with Some value -> value | None -> "");
       on_refresh; active_card_uuid; current_drop_target;
       on_drag_start; on_drag_over; on_drop; on_drag_cancel }

and decode_kind budget depth kind obj =
  let bounded_int key maximum default =
    match List.assoc_opt key obj with
    | None -> Ok default
    | Some (Json.Number value)
      when Float.is_finite value && Float.floor value = value && value >= 0. && value <= float_of_int maximum ->
        Ok (int_of_float value)
    | Some _ -> Error (Invalid_field key)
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
      finish [ "content"; "size"; "weight"; "lineHeight"; "color"; "mono"; "align" ]
        (match get_string "content" obj with
         | None -> Error (Invalid_field "content")
         | Some content ->
             let style =
               {
                 size = (match List.assoc_opt "size" obj with Some (Json.Number n) -> Some n | _ -> None);
                 weight = (match List.assoc_opt "weight" obj with Some (Json.Number n) -> Some (int_of_float n) | _ -> None);
                 line_height = (match List.assoc_opt "lineHeight" obj with Some (Json.Number n) when n > 0. && n <= 512. -> Some n | _ -> None);
                 color = (match List.assoc_opt "color" obj with Some (Json.String c) -> Some c | _ -> None);
                 mono = (match List.assoc_opt "mono" obj with Some (Json.Bool b) -> b | _ -> false);
               align = (match List.assoc_opt "align" obj with
                 | Some (Json.String ("start" | "center" | "end" as a)) -> Some a
                 | _ -> None);
               }
             in
             (match style.color with
              | Some c when not (valid_color c) -> Error (Invalid_color c)
              | _ -> Ok (Text { content; style })))
  | "button" ->
      finish [ "label"; "onPress"; "variant"; "icon"; "children" ]
        (match get_string "label" obj, get_callback "onPress" obj with
         | Some label, Ok (Some on_press) -> (
             let variant = match List.assoc_opt "variant" obj with
               | None -> Some Default
               | Some (Json.String "default") -> Some Default
               | Some (Json.String "primary") -> Some Primary
               | Some (Json.String "outline") -> Some Outline
               | Some (Json.String "ghost") -> Some Ghost
               | Some (Json.String "destructive") -> Some Destructive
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
                 Ok (Button { label; on_press; variant; icon; children })
             | Some _, Some _, Error error -> Error error
             | _ -> Error (Invalid_field "variant"))
         | Some _, Ok None -> Error (Invalid_field "onPress")
         | Some _, Error error -> Error error
         | None, _ -> Error (Invalid_field "label"))
  | "grid" ->
      finish [ "columns"; "gap"; "padding"; "children" ]
        (match decode_children budget depth obj with
         | Error error -> Error error
         | Ok children ->
             let columns = (match List.assoc_opt "columns" obj with
               | Some (Json.Number n) when Float.floor n = n -> int_of_float n
               | _ -> 0) in
             if columns < 1 || columns > 24 then Error (Invalid_field "columns")
             else
               let gap = (match List.assoc_opt "gap" obj with Some (Json.Number n) -> int_of_float n | _ -> 0) in
               let padding = (match List.assoc_opt "padding" obj with Some (Json.Number n) -> int_of_float n | _ -> 0) in
               Ok (Grid { columns; gap; padding; children }))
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
      finish [ "gap"; "padding"; "cross"; "background"; "borderColor"; "borderWidth"; "cornerRadius"; "shadow"; "width"; "height"; "children" ]
        (match decode_children budget depth obj, background_of (), bounded_int "borderWidth" 64 0,
               bounded_int "cornerRadius" 128 0, get_bool "shadow" false obj with
         | Error error, _, _, _, _ | _, Error error, _, _, _ | _, _, Error error, _, _
         | _, _, _, Error error, _ | _, _, _, _, Error error -> Error error
         | Ok children, Ok background, Ok border_width, Ok corner_radius, Ok shadow ->
             let dimension key =
               match List.assoc_opt key obj with
               | None -> Ok None
               | Some value -> (
                   match valid_dimension value with
                   | Some value -> Ok (Some value)
                   | None -> Error (Invalid_field key))
             in
             (match dimension "width", dimension "height" with
              | Error error, _ | _, Error error -> Error error
              | Ok width, Ok height ->
             let gap = (match List.assoc_opt "gap" obj with Some (Json.Number n) -> int_of_float n | _ -> 0) in
             let padding = (match List.assoc_opt "padding" obj with Some (Json.Number n) -> int_of_float n | _ -> 0) in
             let cross = (match List.assoc_opt "cross" obj with
               | Some (Json.String ("start" | "center" | "end" as c)) -> Some c
               | _ -> None) in
             let border_color =
               match List.assoc_opt "borderColor" obj with
               | None -> None
               | Some (Json.String color) when valid_color color -> Some color
               | _ -> None in
             (match List.assoc_opt "borderColor" obj with
              | Some (Json.String color) when not (valid_color color) -> Error (Invalid_color color)
              | Some _ when border_color = None -> Error (Invalid_field "borderColor")
              | _ ->
                  if kind = "column" then Ok (Column { gap; padding; cross; background; border_color; border_width; corner_radius; shadow; width; height; children })
                  else Ok (Row { gap; padding; cross; background; border_color; border_width; corner_radius; shadow; width; height; children }))))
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
      finish [ "child" ]
        (match List.assoc_opt "child" obj with
         | Some child -> (
             match decode_node budget (depth + 1) child with
             | Ok node -> Ok (Scroll { child = node })
             | Error error -> Error error)
         | None -> Error (Invalid_field "child"))
  | "text-input" ->
      finish [ "value"; "placeholder"; "onChange"; "onSubmit" ]
        (match get_callback "onChange" obj, get_callback "onSubmit" obj with
         | Ok (Some on_change), Ok on_submit ->
             Ok (Text_input {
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
             Ok (Image { image_source; alt; width; height; min_width; min_height; max_width; max_height })
         | Some _, Error error, _, _, _, _, _ | Some _, _, Error error, _, _, _, _
         | Some _, _, _, Error error, _, _, _ | Some _, _, _, _, Error error, _, _
         | Some _, _, _, _, _, Error error, _ | Some _, _, _, _, _, _, Error error -> Error error
         | Some source, _, _, _, _, _, _ when not (valid_image_source source) -> Error Invalid_url
         | None, _, _, _, _, _, _ -> Error (Invalid_field "url")
         | _ -> Error (Invalid_field "image"))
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
  | "kanban-rich-text" ->
      finish [ "runs" ]
        (match List.assoc_opt "runs" obj with
         | Some runs_json -> (
             match decode_inline_runs runs_json with
             | Ok runs -> Ok (Rich_text { runs })
             | Error error -> Error error)
         | None -> Error (Invalid_field "runs"))
  | "kanban-standard-board" ->
      finish [ "occurrenceId"; "sourceBlockUuid"; "revision"; "mode"; "columns"; "cardWidth";
               "boardMaxWidth"; "layout"; "emptyText"; "refreshLabel"; "onRefresh" ]
        (match decode_kanban_board budget depth false obj with
         | Ok board -> Ok (Kanban_standard_board board)
         | Error error -> Error error)
  | "kanban-dnd-board" ->
      finish [ "occurrenceId"; "sourceBlockUuid"; "revision"; "mode"; "columns"; "cardWidth";
               "boardMaxWidth"; "layout"; "emptyText"; "refreshLabel"; "onRefresh";
               "activeCardUuid"; "dropTarget"; "onDragStart"; "onDragOver"; "onDrop"; "onDragCancel" ]
        (match decode_kanban_board budget depth true obj with
         | Ok board -> Ok (Kanban_dnd_board board)
         | Error error -> Error error)
  | "canvas" ->
      let viewport_number key default validate =
        match List.assoc_opt key obj with
        | None -> Ok default
        | Some (Json.Number value) when validate value -> Ok value
        | Some _ -> Error (Invalid_field key)
      in
      finish [ "children"; "background"; "offsetX"; "offsetY"; "scale"; "panEnabled"; "onPointer"; "onWheel"; "onViewport"; "onMeasure" ]
        (match get_callback "onViewport" obj, get_callback "onPointer" obj,
               get_callback "onWheel" obj, get_callback "onMeasure" obj,
               decode_canvas_children budget depth obj, background_of (),
               viewport_number "offsetX" 0. valid_canvas_coordinate,
               viewport_number "offsetY" 0. valid_canvas_coordinate,
               viewport_number "scale" 1. (fun value -> value >= 0.05 && value <= 32.),
               get_bool "panEnabled" true obj with
         | Ok on_viewport, Ok on_pointer, Ok on_wheel, Ok on_measure, Ok children, Ok background,
           Ok offset_x, Ok offset_y, Ok scale, Ok pan_enabled ->
             Ok (Canvas { children; background; offset_x; offset_y; scale; pan_enabled; on_pointer; on_wheel; on_viewport; on_measure })
         | Error error, _, _, _, _, _, _, _, _, _ | _, Error error, _, _, _, _, _, _, _, _
         | _, _, Error error, _, _, _, _, _, _, _ | _, _, _, Error error, _, _, _, _, _, _
         | _, _, _, _, Error error, _, _, _, _, _ | _, _, _, _, _, Error error, _, _, _, _
         | _, _, _, _, _, _, Error error, _, _, _ | _, _, _, _, _, _, _, Error error, _, _
         | _, _, _, _, _, _, _, _, Error error, _ | _, _, _, _, _, _, _, _, _, Error error -> Error error)
  | _ -> Error (Unknown_node_type kind)

let decode json = decode_node (ref max_nodes) 0 json

(* every callback slot referenced anywhere in the tree — the broker uses
   this to validate slots and the host to dispatch events *)
let rec callbacks node =
  let option_callbacks = function Some slot -> [ slot ] | None -> [] in
  let board_callbacks board =
    option_callbacks board.on_refresh
    @ option_callbacks board.on_drag_start
    @ option_callbacks board.on_drag_over
    @ option_callbacks board.on_drop
    @ option_callbacks board.on_drag_cancel
    @ List.concat_map
        (fun column ->
          List.concat_map (fun card -> callbacks card.card_body) (Array.to_list column.column_cards))
        (Array.to_list board.board_columns)
  in
  match node with
  | Text _ | Divider | Spacer _ | Progress _ | Link _ | Image _ | Math _ | Block _ | Circle _ | Rich_text _ -> []
  | Kanban_standard_board board | Kanban_dnd_board board -> board_callbacks board
  | Button button -> [ button.on_press ]
  | Slider slider -> [ slider.on_change ]
  | Text_input input ->
      input.on_change :: (match input.on_submit with Some s -> [ s ] | None -> [])
  | Checkbox checkbox -> [ checkbox.on_toggle ]
  | Column column -> List.concat_map callbacks (Array.to_list column.children)
  | Row row -> List.concat_map callbacks (Array.to_list row.children)
  | Grid grid -> List.concat_map callbacks (Array.to_list grid.children)
  | Overlay overlay -> List.concat_map callbacks (Array.to_list overlay.children)
  | Aligned aligned -> callbacks aligned.child
  | Hoverable hoverable -> hoverable.on_hover :: callbacks hoverable.child
  | Scroll scroll -> callbacks scroll.child
  | Canvas canvas ->
      let child_callbacks = function
        | Canvas_node positioned -> callbacks positioned.child
        | Canvas_path _ -> []
      in
      (match canvas.on_pointer with Some slot -> [ slot ] | None -> [])
      @ (match canvas.on_wheel with Some slot -> [ slot ] | None -> [])
      @ (match canvas.on_viewport with Some slot -> [ slot ] | None -> [])
      @ (match canvas.on_measure with Some slot -> [ slot ] | None -> [])
      @ List.concat_map child_callbacks (Array.to_list canvas.children)
