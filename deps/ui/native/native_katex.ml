type runtime

external qjs_create : unit -> runtime = "logseq_qjs_create"
external qjs_eval : runtime -> string -> string = "logseq_qjs_eval"

type text_item = {
  x : float;
  y : float;
  text : string;
  advance : float;
  right_overhang : float;
  ascent : float;
  descent : float;
  source_offset : int option;
  font : string;
  size : float;
  italic : bool;
  bold : bool;
}

type svg_item = {
  sx : float;
  sy : float;
  sw : float;
  sh : float;
  view_box : float array;
  preserve : string;
  paths : string list;
}

type rule_item = { rx : float; ry : float; rw : float; rh : float }

type item =
  | Text of text_item
  | Rule of rule_item
  | Svg of svg_item

type layout = {
  width : float;
  height : float;
  depth : float;
  items : item list;
}

let runtime = ref None

let eval runtime source = qjs_eval runtime source

let runtime () =
  match !runtime with
  | Some runtime -> runtime
  | None ->
      let rt = qjs_create () in
      ignore (eval rt "var self = globalThis;");
      ignore (eval rt Katex_bundle.katex_js);
      ignore (eval rt Katex_bundle.mhchem_js);
      ignore (eval rt Katex_bundle.metrics_js);
      ignore (eval rt Katex_bundle.layout_js);
      runtime := Some rt;
      rt

let json_string value = Yojson.Safe.to_string (`String value)

(* QuickJS has no Intl.Segmenter. Keep multi-scalar literals together when
   KaTeX combines adjacent symbols into a single paint run. *)
let compound_graphemes tex =
  let text = Result.get_ok (Moji.Utf8.of_string tex) in
  let clusters = ref [] in
  Moji.Grapheme.iter Moji.Bytes (fun span ->
    if Moji.offset_to_int span.stop - Moji.offset_to_int span.start > 1 then begin
      let cluster = Result.get_ok (Moji.slice Bytes text span) in
      if Moji.length_to_int (Moji.measure Scalars cluster) > 1 then
        clusters := cluster :: !clusters
    end) text;
  List.sort_uniq (fun a b -> String.compare (Moji.Utf8.to_string b) (Moji.Utf8.to_string a)) !clusters
  |> List.map (fun cluster -> `String (Moji.Utf8.to_string cluster))
  |> fun values -> Yojson.Safe.to_string (`List values)

let float_member json name =
  match Yojson.Safe.Util.member name json with
  | `Int value -> float value
  | `Float value -> value
  | _ -> invalid_arg ("KaTeX layout missing numeric field " ^ name)

let bool_member json name =
  match Yojson.Safe.Util.member name json with
  | `Bool value -> value
  | _ -> invalid_arg ("KaTeX layout missing boolean field " ^ name)

let string_member json name =
  Yojson.Safe.Util.member name json |> Yojson.Safe.Util.to_string

let parse_item = function
  | `Assoc fields as json -> (
      match Yojson.Safe.Util.member "type" json with
      | `String "text" ->
          Text
            { x = float_member json "x"
            ; y = float_member json "y"
            ; text = string_member json "text"
            ; advance = float_member json "advance"
            ; right_overhang = float_member json "rightOverhang"
            ; ascent = float_member json "ascent"
            ; descent = float_member json "descent"
            ; source_offset =
                (match List.assoc_opt "sourceOffset" fields with
                 | Some (`Int value) -> Some value
                 | _ -> None)
            ; font = string_member json "font"
            ; size = float_member json "size"
            ; italic = bool_member json "italic"
            ; bold = bool_member json "bold"
            }
      | `String "rule" ->
          Rule
            { rx = float_member json "x"
            ; ry = float_member json "y"
            ; rw = float_member json "w"
            ; rh = float_member json "h"
            }
      | `String "svg" ->
          let number = function
            | `Int value -> float value
            | `Float value -> value
            | _ -> invalid_arg "KaTeX SVG viewBox contains a non-number"
          in
          Svg
            { sx = float_member json "x"
            ; sy = float_member json "y"
            ; sw = float_member json "w"
            ; sh = float_member json "h"
            ; view_box =
                (match List.assoc_opt "viewBox" fields with
                 | Some (`List values) -> Array.of_list (List.map number values)
                 | _ -> [||])
            ; preserve = string_member json "preserve"
            ; paths =
                (match List.assoc_opt "paths" fields with
                 | Some (`List values) -> List.map Yojson.Safe.Util.to_string values
                 | _ -> [])
            }
      | _ -> invalid_arg "KaTeX layout contains an unknown item type")
  | _ -> invalid_arg "KaTeX layout item is not an object"

let parse text =
  let json = Yojson.Safe.from_string text in
  let items =
    match Yojson.Safe.Util.member "items" json with
    | `List values -> List.map parse_item values
    | _ -> invalid_arg "KaTeX layout items are not a list"
  in
  { width = float_member json "width"
  ; height = float_member json "height"
  ; depth = float_member json "depth"
  ; items
  }

let cache = Hashtbl.create 128
let cache_mutex = Mutex.create ()
let insertion_order = Queue.create ()

let max_tex_length = 2048
let max_extent_em = 128.
let max_items = 512

let finite_positive_or_zero value = Float.is_finite value && value >= 0.

let valid_layout layout =
  finite_positive_or_zero layout.width
  && finite_positive_or_zero layout.height
  && finite_positive_or_zero layout.depth
  && layout.width <= max_extent_em
  && layout.height +. layout.depth <= max_extent_em
  && List.length layout.items <= max_items

let layout_uncached ~tex ~display =
  if String.length tex > max_tex_length then Error "KaTeX input is too large"
  else
    try
      let source =
        Printf.sprintf "logseqKatexLayout(%s,%b,%s)" (json_string tex)
          display (compound_graphemes tex)
      in
      let layout = parse (eval (runtime ()) source) in
      if valid_layout layout then Ok layout
      else Error "KaTeX layout exceeds native rendering bounds"
    with
    | Failure message -> Error message
    | Invalid_argument message -> Error message
    | Yojson.Json_error message -> Error message

let layout ~tex ~display =
  let key = (tex, display) in
  Mutex.lock cache_mutex;
  Fun.protect ~finally:(fun () -> Mutex.unlock cache_mutex) (fun () ->
    match Hashtbl.find_opt cache key with
    | Some result -> result
    | None ->
        let result = layout_uncached ~tex ~display in
        if Hashtbl.length cache >= 256 then Hashtbl.remove cache (Queue.take insertion_order);
        Queue.add key insertion_order;
        Hashtbl.add cache key result;
        result)

(* KaTeX applies a 1.21em root font-size in browser CSS. Match that scale
   here because layout metrics are expressed in root ems. *)
let default_font_size = 15.
let body_size ?(font_size = default_font_size) () = font_size *. 1.21

let raster_unit ?(font_size = default_font_size) () = 2. *. body_size ~font_size ()
let raster_pad = 4.
let raster_extent ?(font_size = default_font_size) extent =
  Float.ceil (extent *. raster_unit ~font_size () +. 2. *. raster_pad)

let logical_size ?(font_size = default_font_size) layout =
  let body = body_size ~font_size () in
  ( int_of_float (Float.ceil (layout.width *. body)) + 4
  , int_of_float (Float.ceil ((layout.height +. layout.depth) *. body)) + 4
  , int_of_float (Float.round (layout.depth *. body)) )

(* Convert normalized image coordinates to the same padded backing
   bitmap coordinates used by Host_math. *)
let source_offset_at ?(font_size = default_font_size) layout ~x ~y =
  let position value extent =
    (value *. raster_extent ~font_size extent -. raster_pad) /. raster_unit ~font_size ()
  in
  let x = position x layout.width in
  let y = layout.height -. position y (layout.height +. layout.depth) in
  match List.filter_map
    (function Text item when x >= item.x
                             && x <= item.x +. item.advance +. item.right_overhang
                             && y >= item.y -. item.descent
                             && y <= item.y +. item.ascent ->
        Some item.source_offset
      | _ -> None)
    layout.items
  with
  | [ Some offset ] -> Some offset
  | _ -> None

let resource_prefix = "logseq-math:"
let is_resource_url = String.starts_with ~prefix:resource_prefix

type resource = {
  tex : string;
  display : bool;
  ink : string option;
  font_size : float option;
}

let resource_url ?ink ?font_size ~tex ~display ~dark () =
  let _ = dark in
  let ink = match ink with
    | Some value -> value
    | None -> "auto" in
  let size = int_of_float (Float.round ((Option.value font_size ~default:default_font_size) *. 1000.)) in
  Printf.sprintf "%s%s:%d:%s:%s" resource_prefix (if display then "1" else "0")
    size ink (Uri.pct_encode ~component:`Query_value tex)

let resource_of_url url =
  let i = String.length resource_prefix in
  let n = String.length url in
  let flag c = c = '0' || c = '1' in
  if is_resource_url url && n > i + 4 && flag url.[i] && url.[i + 1] = ':' then
    match String.index_from_opt url (i + 2) ':' with
    | None -> None
    | Some size_end -> (
        match String.index_from_opt url (size_end + 1) ':' with
        | None -> None
        | Some ink_end ->
            let size = int_of_string_opt (String.sub url (i + 2) (size_end - i - 2)) in
            let ink = String.sub url (size_end + 1) (ink_end - size_end - 1) in
            let tex_start = ink_end + 1 in
            let parsed_ink =
              if ink = "auto" then Some None
              else if String.length ink = 7 && ink.[0] = '#' then Some (Some ink)
              else None
            in
            (match size, parsed_ink with
             | Some size, Some ink when size >= 4000 && size <= 256000 ->
                 Some {
                   tex = Uri.pct_decode (String.sub url tex_start (n - tex_start));
                   display = url.[i] = '1';
                   ink;
                   font_size = Some (float size /. 1000.);
                 }
             | _ -> None))
  else None
