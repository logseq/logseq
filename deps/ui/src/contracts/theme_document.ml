(* Portable theme document validation.

   A theme document is data, never CSS. Validation is deliberately
   fail-closed: unknown token paths, malformed scalar values, duplicate
   object keys, unsafe asset references and cyclic color derivations are
   hard errors. The module is pure and portable; package integrity and
   file-byte validation belong to the platform package store. *)

type appearance =
  | Adaptive
  | Light_only
  | Dark_only

type error =
  | Not_an_object of string
  | Unknown_keys of string * string list
  | Duplicate_keys of string * string list
  | Missing_field of string
  | Invalid_field of string
  | Invalid_value of string
  | Unknown_token of string
  | Unknown_mode of string
  | Duplicate_asset of string
  | Invalid_asset of string
  | Invalid_reference of string
  | Reference_cycle of string
  | Document_too_large
  | Document_too_deep
  | String_too_long of string

type font_asset = {
  font_id : string;
  font_family : string;
  font_path : string;
  font_weight : int;
  font_style : string;
}

type image_asset = {
  image_id : string;
  image_path : string;
}

type t = {
  appearance : appearance;
  fonts : font_asset list;
  images : image_asset list;
  shared : Json.t;
  light : Json.t;
  dark : Json.t;
}

let error_name = function
  | Not_an_object _ -> "theme:not-an-object"
  | Unknown_keys _ -> "theme:unknown-keys"
  | Duplicate_keys _ -> "theme:duplicate-keys"
  | Missing_field f -> "theme:missing-" ^ f
  | Invalid_field f -> "theme:invalid-" ^ f
  | Invalid_value f -> "theme:invalid-value:" ^ f
  | Unknown_token p -> "theme:unknown-token:" ^ p
  | Unknown_mode m -> "theme:unknown-mode:" ^ m
  | Duplicate_asset id -> "theme:duplicate-asset:" ^ id
  | Invalid_asset id -> "theme:invalid-asset:" ^ id
  | Invalid_reference token -> "theme:invalid-reference:" ^ token
  | Reference_cycle token -> "theme:reference-cycle:" ^ token
  | Document_too_large -> "theme:document-too-large"
  | Document_too_deep -> "theme:document-too-deep"
  | String_too_long _ -> "theme:string-too-long"

let error_detail error =
  match error with
  | Not_an_object path -> "object expected at " ^ path
  | Unknown_keys (path, keys) -> "unknown keys at " ^ path ^ ": " ^ String.concat "," keys
  | Duplicate_keys (path, keys) -> "duplicate keys at " ^ path ^ ": " ^ String.concat "," keys
  | Missing_field field -> "missing " ^ field
  | Invalid_field field -> "invalid " ^ field
  | Invalid_value path -> "invalid value at " ^ path
  | Unknown_token path -> "unknown token path " ^ path
  | Unknown_mode mode -> "unknown mode " ^ mode
  | Duplicate_asset id -> "duplicate asset id " ^ id
  | Invalid_asset id -> "invalid asset " ^ id
  | Invalid_reference token -> "invalid color reference " ^ token
  | Reference_cycle token -> "cyclic color reference " ^ token
  | Document_too_large -> "theme document exceeds the token-count limit"
  | Document_too_deep -> "theme document exceeds the nesting-depth limit"
  | String_too_long path -> "string too long at " ^ path

let ( let* ) = Result.bind

let object_entries path json =
  match Json.as_object json with
  | Some entries ->
      let rec duplicates seen dup = function
        | [] -> List.rev dup
        | (key, _) :: rest ->
            if List.mem key seen then duplicates seen (key :: dup) rest
            else duplicates (key :: seen) dup rest
      in
      let dup = duplicates [] [] entries in
      if dup <> [] then Error (Duplicate_keys (path, dup)) else Ok entries
  | None -> Error (Not_an_object path)

let unknown_keys _path allowed entries =
  List.filter_map
    (fun (key, _) -> if List.mem key allowed then None else Some key)
    entries

let require_keys path allowed entries =
  let unknown = unknown_keys path allowed entries in
  if unknown <> [] then Error (Unknown_keys (path, unknown)) else Ok ()

let get_required entries key =
  match List.assoc_opt key entries with
  | Some value -> Ok value
  | None -> Error (Missing_field key)

let finite n = classify_float n <> Float.FP_nan && classify_float n <> Float.FP_infinite

let number_at path json ~min_value ~max_value =
  match json with
  | Json.Number n when finite n && n >= min_value && n <= max_value -> Ok n
  | _ -> Error (Invalid_value path)

let int_at path json ~min_value ~max_value =
  match json with
  | Json.Number n when finite n && Float.is_integer n ->
      let i = int_of_float n in
      if i >= min_value && i <= max_value then Ok i else Error (Invalid_value path)
  | _ -> Error (Invalid_value path)

let string_at path json =
  match json with
  | Json.String s when String.length s <= 512 -> Ok s
  | Json.String _ -> Error (String_too_long path)
  | _ -> Error (Invalid_value path)

let valid_id s =
  let n = String.length s in
  n >= 1 && n <= 128
  && String.for_all
       (fun c ->
          (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
          || (c >= '0' && c <= '9') || c = '-' || c = '_' || c = '.')
       s

let valid_family s =
  let n = String.length s in
  n >= 1 && n <= 128
  && String.for_all
       (fun c ->
          Char.code c >= 0x20
          && not (List.mem c [ ';'; '{'; '}'; '('; ')'; '<'; '>'; '\"'; '\'' ]))
       s

let path_safe s = Plugin_manifest.valid_main s

let extension s =
  match String.rindex_opt s '.' with
  | None -> ""
  | Some i -> String.lowercase_ascii (String.sub s (i + 1) (String.length s - i - 1))

let is_hex_digit c =
  (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')

let valid_hex s =
  let n = String.length s in
  n >= 4 && n <= 9 && s.[0] = '#'
  && (n = 4 || n = 5 || n = 7 || n = 9)
  && String.for_all is_hex_digit (String.sub s 1 (n - 1))

let validate_hsl path entries =
  let* () = require_keys path [ "h"; "s"; "l"; "alpha" ] entries in
  let* h_json = get_required entries "h" in
  let* s_json = get_required entries "s" in
  let* l_json = get_required entries "l" in
  let* _ = number_at (path ^ ".h") h_json ~min_value:0. ~max_value:360. in
  let* _ = number_at (path ^ ".s") s_json ~min_value:0. ~max_value:100. in
  let* _ = number_at (path ^ ".l") l_json ~min_value:0. ~max_value:100. in
  match List.assoc_opt "alpha" entries with
  | None -> Ok ()
  | Some alpha ->
      let* _ = number_at (path ^ ".alpha") alpha ~min_value:0. ~max_value:1. in
      Ok ()

let rec validate_color path json =
  match json with
  | Json.String s ->
      if valid_hex s then Ok () else Error (Invalid_value path)
  | Json.Object entries -> (
      match List.assoc_opt "type" entries with
      | Some (Json.String "literal") ->
          let* () = require_keys path [ "type"; "value" ] entries in
          let* value = get_required entries "value" in
          validate_color (path ^ ".value") value
      | Some (Json.String "ref") ->
          let* () = require_keys path [ "type"; "token" ] entries in
          let* token_json = get_required entries "token" in
          let* token = string_at (path ^ ".token") token_json in
          if String.length token <= 256 then Ok () else Error (Invalid_reference token)
      | Some (Json.String "mix") ->
          let* () = require_keys path [ "type"; "color"; "with"; "ratio" ] entries in
          let* color = get_required entries "color" in
          let* with_json = get_required entries "with" in
          let* ratio_json = get_required entries "ratio" in
          let* with_value = string_at (path ^ ".with") with_json in
          if with_value <> "transparent" then Error (Invalid_value (path ^ ".with"))
          else
            let* _ = number_at (path ^ ".ratio") ratio_json ~min_value:0. ~max_value:1. in
            validate_color (path ^ ".color") color
      | Some _ -> Error (Invalid_value path)
      | None ->
          let* entries = object_entries path json in
          validate_hsl path entries)
  | _ -> Error (Invalid_value path)

let validate_length path json ~allow_negative =
  let entries_error () = Error (Invalid_value path) in
  match object_entries path json with
  | Error _ -> entries_error ()
  | Ok entries -> (
      let keys = List.map fst entries in
      let valid_key = match keys with [ "px" ] | [ "rem" ] | [ "em" ] -> true | _ -> false in
      if not valid_key then entries_error ()
      else
        let key, value = List.hd entries in
        let max_value = match key with "px" -> 2048. | _ -> 128. in
        let min_value = if allow_negative then -. max_value else 0. in
        let* _ = number_at (path ^ "." ^ key) value ~min_value ~max_value in
        Ok ())

let validate_number path json =
  match json with
  | Json.Number n when finite n && n >= 0. && n <= 16. -> Ok ()
  | _ -> Error (Invalid_value path)

let validate_alpha path json =
  match json with
  | Json.Number n when finite n && n >= 0. && n <= 1. -> Ok ()
  | _ -> Error (Invalid_value path)

let validate_duration path json =
  match object_entries path json with
  | Error _ -> Error (Invalid_value path)
  | Ok entries -> (
      match entries with
      | [ ("ms", value) ] ->
          let* _ = number_at (path ^ ".ms") value ~min_value:0. ~max_value:2000. in
          Ok ()
      | [ ("s", value) ] ->
          let* _ = number_at (path ^ ".s") value ~min_value:0. ~max_value:2. in
          Ok ()
      | _ -> Error (Invalid_value path))

let font_fallbacks =
  [ "system-ui"; "system-serif"; "system-monospace"; "sans-serif"; "serif"; "monospace" ]

let validate_font path asset_ids json =
  let* entries = object_entries path json in
  let* () = require_keys path [ "asset"; "fallback" ] entries in
  let* fallback_json = get_required entries "fallback" in
  let* fallback = string_at (path ^ ".fallback") fallback_json in
  if not (List.mem fallback font_fallbacks) then Error (Invalid_value (path ^ ".fallback"))
  else
    match List.assoc_opt "asset" entries with
    | None -> Ok ()
    | Some asset_json ->
        let* id = string_at (path ^ ".asset") asset_json in
        if List.mem id asset_ids then Ok () else Error (Invalid_asset id)

let validate_paint path asset_ids json =
  let* entries = object_entries path json in
  match List.assoc_opt "type" entries with
  | Some (Json.String "solid") ->
      let* () = require_keys path [ "type"; "color" ] entries in
      let* color = get_required entries "color" in
      validate_color (path ^ ".color") color
  | Some (Json.String "linear-gradient") | Some (Json.String "radial-gradient") ->
      let* () = require_keys path [ "type"; "stops" ] entries in
      let* stops_json = get_required entries "stops" in
      (match Json.as_array stops_json with
       | Some stops when Array.length stops >= 2 && Array.length stops <= 16 ->
           let rec loop i =
             if i >= Array.length stops then Ok ()
             else
               let stop_path = path ^ ".stops." ^ string_of_int i in
               let* stop_entries = object_entries stop_path stops.(i) in
               let* () = require_keys stop_path [ "color"; "offset" ] stop_entries in
               let* color = get_required stop_entries "color" in
               let* offset = get_required stop_entries "offset" in
               let* () = validate_color (stop_path ^ ".color") color in
               let* _ = number_at (stop_path ^ ".offset") offset ~min_value:0. ~max_value:1. in
               loop (i + 1)
           in
           loop 0
       | _ -> Error (Invalid_value (path ^ ".stops")))
  | Some (Json.String "image") ->
      let* () = require_keys path [ "type"; "asset" ] entries in
      let* asset_json = get_required entries "asset" in
      let* id = string_at (path ^ ".asset") asset_json in
      if List.mem id asset_ids then Ok () else Error (Invalid_asset id)
  | _ -> Error (Invalid_value path)

let validate_material path _asset_ids json =
  let* entries = object_entries path json in
  let* () =
    require_keys path
      [ "color"; "backdrop"; "fallbackColor"; "shadow"; "border"; "radius" ]
      entries
  in
  let validate_optional key validate =
    match List.assoc_opt key entries with
    | None -> Ok ()
    | Some value -> validate (path ^ "." ^ key) value
  in
  let* () = validate_optional "color" validate_color in
  let* () = validate_optional "fallbackColor" validate_color in
  let* () =
    validate_optional "backdrop" (fun p value ->
        let* backdrop = object_entries p value in
        let* () = require_keys p [ "blur"; "saturate"; "brightness" ] backdrop in
        let* () =
          match List.assoc_opt "blur" backdrop with
          | None -> Ok ()
          | Some blur -> validate_length (p ^ ".blur") blur ~allow_negative:false
        in
        let* () =
          match List.assoc_opt "saturate" backdrop with
          | None -> Ok ()
          | Some saturate ->
              let* _ = number_at (p ^ ".saturate") saturate ~min_value:0. ~max_value:4. in
              Ok ()
        in
        match List.assoc_opt "brightness" backdrop with
        | None -> Ok ()
        | Some brightness ->
            let* _ = number_at (p ^ ".brightness") brightness ~min_value:0. ~max_value:4. in
            Ok ())
  in
  let* () =
    validate_optional "shadow" (fun p value ->
        let* shadow = object_entries p value in
        let* () = require_keys p [ "x"; "y"; "blur"; "color" ] shadow in
        let* x = get_required shadow "x" in
        let* y = get_required shadow "y" in
        let* blur = get_required shadow "blur" in
        let* color = get_required shadow "color" in
        let* _ = number_at (p ^ ".x") x ~min_value:(-128.) ~max_value:128. in
        let* _ = number_at (p ^ ".y") y ~min_value:(-128.) ~max_value:128. in
        let* _ = number_at (p ^ ".blur") blur ~min_value:0. ~max_value:256. in
        validate_color (p ^ ".color") color)
  in
  let* () =
    validate_optional "border" (fun p value ->
        let* border = object_entries p value in
        let* () = require_keys p [ "width"; "color" ] border in
        let* width = get_required border "width" in
        let* color = get_required border "color" in
        let* _ = number_at (p ^ ".width") width ~min_value:0. ~max_value:16. in
        validate_color (p ^ ".color") color)
  in
  validate_optional "radius" (fun p value ->
      match value with
      | Json.Object entries
        when List.assoc_opt "type" entries = Some (Json.String "ref") -> (
          let* () = require_keys p [ "type"; "token" ] entries in
          match List.assoc_opt "token" entries with
          | Some (Json.String token)
            when List.mem token [ "radius.xs"; "radius.sm"; "radius.md"; "radius.pill"
                                ; "shape.radius.xs"; "shape.radius.sm"; "shape.radius.md"; "shape.radius.pill" ] ->
              Ok ()
          | _ -> Error (Invalid_reference p))
      | _ -> validate_length p value ~allow_negative:false)

type leaf =
  | Color_leaf
  | Color_scale
  | Length_leaf
  | Signed_length_leaf
  | Number_leaf
  | Weight_leaf
  | Alpha_leaf
  | Font_leaf
  | Enum_leaf of string list
  | Duration_leaf
  | Paint_leaf
  | Material_leaf

type schema =
  | Leaf of leaf
  | Group of (string * schema) list

let color = Leaf Color_leaf
let length = Leaf Length_leaf
let number = Leaf Number_leaf
let alpha = Leaf Alpha_leaf
let font = Leaf Font_leaf
let enum values = Leaf (Enum_leaf values)
let duration = Leaf Duration_leaf
let paint = Leaf Paint_leaf
let material = Leaf Material_leaf

let color_group entries = Group entries

let editor_color_entries =
  [ "link", color; "linkHover", color; "linkRef", color; "linkRefHover", color
  ; "blockRef", color; "bracket", color; "decoration", color; "decorationHover", color
  ; "heading", color; "tagText", color; "tagHover", color; "tagBackground", color
  ; "tagBorder", color; "bullet", color; "bulletBorder", color; "bulletHover", color
  ; "bulletActive", color; "thread", color; "quoteText", color; "quoteBackground", color
  ; "quoteBorder", color; "quoteBorderWidth", length; "inlineCodeText", color
  ; "inlineCodeBackground", color; "inlineCodePadding", length; "codeText", color
  ; "codeBackground", color; "codeBorder", color; "codeLineNumber", color
  ; "codeActiveLine", color; "codeLanguageBadge", color; "codeCaretWidth", length
  ; "markText", color; "markBackground", color; "checkboxCheck", color
  ; "checkboxBorder", color; "checkboxFill", color; "priority", color
  ; "timestamp", color; "caret", color ]

let token_schema =
  Group
    [ "scales", Group
        [ "neutral", Leaf Color_scale; "neutralAlpha", Leaf Color_scale
        ; "accent", Leaf Color_scale; "accentAlpha", Leaf Color_scale ]
    ; "colors", Group
        [ "surface", Group
            [ "canvas", color; "raised", color; "sunken", color; "selected", color
            ; "elevated", color; "overlay", color ]
        ; "text", Group
            [ "primary", color; "secondary", color; "muted", color; "title", color
            ; "onAccent", color; "onActive", color; "sidebar", color ]
        ; "border", Group
            [ "primary", color; "secondary", color; "tertiary", color; "guide", color
            ; "focus", color ]
        ; "accent", Group
            [ "primary", color; "hover", color; "active", color; "onAccent", color
            ; "onActive", color ]
        ; "interaction", Group
            [ "rest", color; "hover", color; "active", color; "selectionBackground", color
            ; "selectionText", color; "blockHighlight", color; "focusRing", color ]
        ; "chrome", Group
            [ "menuHover", color; "menuChosen", color; "icon", color; "searchIcon", color
            ; "notificationBackground", color; "notificationText", color
            ; "scrollbarForeground", color; "scrollbarBackground", color
            ; "scrollbarHover", color ]
        ; "editor", color_group editor_color_entries
        ; "property", Group
            [ "keyText", color; "valueText", color; "background", color
            ; "pageBackground", color; "border", color; "pillText", color
            ; "pillBackground", color; "pillBorder", color ]
        ; "table", Group
            [ "stripe", color; "headerText", color; "headerBackground", color
            ; "rowHover", color; "resizeHandle", color ]
        ]
    ; "typography", Group
        [ "body", Group
            [ "font", font; "size", length; "lineHeight", number; "weight", Leaf Weight_leaf
            ; "letterSpacing", Leaf Signed_length_leaf ]
        ; "title", Group
            [ "size", length; "lineHeight", number; "weight", Leaf Weight_leaf; "letterSpacing", Leaf Signed_length_leaf ]
        ; "heading", Group
            [ "lineHeight", number; "weight", Leaf Weight_leaf; "letterSpacing", Leaf Signed_length_leaf ]
        ; "code", Group [ "font", font ]
        ; "property", Group
            [ "keySize", length; "valueSize", length; "lineHeight", number; "keyWeight", number ]
        ; "sidebarItem", Group [ "size", length ]
        ]
    ; "layout", Group
        [ "contentWidth", Group [ "regular", length; "wide", length ]
        ; "leftSidebarWidth", length; "blockPadding", length
        ; "pageTopPadding", length; "propertyPadding", length ]
    ; "shape", Group
        [ "radius", Group [ "xs", length; "sm", length; "md", length; "pill", length ]
        ; "borderWidth", Group [ "hairline", length; "emphasis", length ]
        ; "scrollbarWidth", length ]
    ; "scene", Group
        [ "canvas", paint
        ; "wallpaper", Group
            [ "paint", paint; "position", enum [ "center"; "top"; "bottom"; "left"; "right" ]
            ; "size", enum [ "cover"; "contain"; "auto" ]; "blur", length
            ; "overscan", length ]
        ; "veil", color ]
    ; "materials", Group
        [ "app", material; "header", material; "sidebar", material; "card", material
        ; "table", material; "input", material; "button", material; "menu", material
        ; "popup", material; "dialog", material; "commandPalette", material
        ; "notification", material; "overlay", material ]
    ; "motion", Group
        [ "duration", Group [ "fast", duration; "normal", duration; "slow", duration ]
        ; "easing", enum [ "linear"; "ease"; "ease-out"; "emphasized" ]
        ; "entrance", enum [ "none"; "fade"; "scale"; "scale-fade" ] ]
    ; "variants", Group
        [ "linkDecoration", enum [ "none"; "underline"; "dashed" ]
        ; "propertyPill", enum [ "inherit"; "filled"; "outline"; "quiet" ]
        ; "tableSurface", enum [ "inherit"; "plain"; "striped"; "glass" ]
        ; "headerSidebarBlend", enum [ "none"; "match"; "gradient" ] ]
    ]

let schema_get path schema =
  let rec descend current = function
    | [] -> Some current
    | part :: rest -> (
        match current with
        | Leaf _ -> None
        | Group entries -> (
            match List.assoc_opt part entries with
            | Some next -> descend next rest
            | None -> None))
  in
  descend schema (String.split_on_char '.' path)

let schema_has_color_path path =
  let scale_step prefix =
    match String.split_on_char '.' prefix with
    | [ scale; step ] | [ "scales"; scale; step ] ->
        if not (List.mem scale [ "neutral"; "neutralAlpha"; "accent"; "accentAlpha" ]) then false
        else
          (match int_of_string_opt step with
           | Some step -> step >= 1 && step <= 12
           | None -> false)
    | _ -> false
  in
  match schema_get path token_schema with
  | Some (Leaf Color_leaf) -> true
  | _ -> scale_step path

let validate_leaf path asset_ids leaf json =
  match leaf with
  | Color_leaf -> validate_color path json
  | Color_scale -> (
      match Json.as_array json with
      | Some values when Array.length values = 12 ->
          let rec loop i =
            if i >= 12 then Ok ()
            else
              let* () = validate_color (path ^ "." ^ string_of_int i) values.(i) in
              loop (i + 1)
          in
          loop 0
      | _ -> Error (Invalid_value path))
  | Length_leaf -> validate_length path json ~allow_negative:false
  | Signed_length_leaf -> validate_length path json ~allow_negative:true
  | Number_leaf -> validate_number path json
  | Weight_leaf -> (match json with Json.Number n when finite n && Float.is_integer n && n >= 100. && n <= 900. -> Ok () | _ -> Error (Invalid_value path))
  | Alpha_leaf -> validate_alpha path json
  | Font_leaf -> validate_font path asset_ids json
  | Enum_leaf values -> (
      match json with
      | Json.String value when List.mem value values -> Ok ()
      | _ -> Error (Invalid_value path))
  | Duration_leaf -> validate_duration path json
  | Paint_leaf -> validate_paint path asset_ids json
  | Material_leaf -> validate_material path asset_ids json

let validate_tokens ?(path = "") schema asset_ids json =
  let rec loop path schema json =
    match schema with
    | Leaf leaf -> validate_leaf path asset_ids leaf json
    | Group fields -> (
        let* entries = object_entries (if path = "" then "tokens" else path) json in
        let allowed = List.map fst fields in
        let first_unknown =
          List.find_opt (fun (key, _) -> not (List.mem key allowed)) entries
        in
        let* () =
          match first_unknown with
          | Some (key, _) ->
              Error (Unknown_token (if path = "" then key else path ^ "." ^ key))
          | None -> Ok ()
        in
        let rec validate_entries = function
          | [] -> Ok ()
          | (key, value) :: rest -> (
              match List.assoc_opt key fields with
              | None -> Error (Unknown_token (if path = "" then key else path ^ "." ^ key))
              | Some child ->
                  let child_path = if path = "" then key else path ^ "." ^ key in
                  let* () = loop child_path child value in
                  validate_entries rest)
        in
        validate_entries entries)
  in
  loop path schema json

let rec collect_color_refs json acc =
  match json with
  | Json.Object entries -> (
      match List.assoc_opt "type" entries with
      | Some (Json.String "ref") -> (
          match List.assoc_opt "token" entries with
          | Some (Json.String token) -> token :: acc
          | _ -> acc)
      | _ -> List.fold_left (fun acc (_, value) -> collect_color_refs value acc) acc entries)
  | Json.Array values ->
      Array.fold_left (fun acc value -> collect_color_refs value acc) acc values
  | _ -> acc

let rec token_color_exprs prefix schema json acc =
  match schema, json with
  | Leaf Color_leaf, value -> (prefix, value) :: acc
  | Leaf Color_scale, Json.Array values ->
      Array.fold_left
        (fun (index, acc) value ->
           (index + 1, (prefix ^ "." ^ string_of_int index, value) :: acc))
        (1, acc) values
      |> snd
  | Group fields, Json.Object entries ->
      List.fold_left
        (fun acc (key, value) ->
           match List.assoc_opt key fields with
           | Some child -> token_color_exprs (if prefix = "" then key else prefix ^ "." ^ key) child value acc
           | None -> acc)
        acc entries
  | _ -> acc

(* Reference tokens may use the short scale-step alias (accent.1) while
   expression paths are always canonical (scales.accent.1). Cycle detection
   must compare one canonical form: an alias edge that never matches a
   canonical path is invisible to the DFS, yet the compiler resolves both
   forms — so an unchecked alias cycle passes validation and then loops
   forever during compilation on the UI thread. *)
let canonical_ref_token token =
  match String.split_on_char '.' token with
  | [ scale; step ]
    when List.mem scale [ "neutral"; "neutralAlpha"; "accent"; "accentAlpha" ] -> (
      match int_of_string_opt step with
      | Some step when step >= 1 && step <= 12 -> "scales." ^ token
      | _ -> token)
  | _ -> token

let validate_references tree =
  let exprs = token_color_exprs "" token_schema tree [] in
  let refs_of expr = List.map canonical_ref_token (collect_color_refs expr []) in
  let edges =
    List.concat_map
      (fun (path, expr) ->
        List.filter_map
          (fun token -> if token = path then None else Some (path, token))
          (refs_of expr))
      exprs
  in
  let direct =
    List.filter_map
      (fun (path, expr) ->
        if List.mem path (refs_of expr) then Some path else None)
      exprs
  in
  let invalid =
    List.filter
      (fun token -> not (schema_has_color_path token))
      (List.concat_map (fun (_, expr) -> refs_of expr) exprs)
  in
  match invalid with
  | token :: _ -> Error (Invalid_reference token)
  | [] -> (
      match direct with
      | token :: _ -> Error (Reference_cycle token)
      | [] ->
          let rec visit visiting done_paths path =
            if List.mem path done_paths then Ok done_paths
            else if List.mem path visiting then Error (Reference_cycle path)
            else
              let nexts =
                List.filter_map
                  (fun (from, target) -> if from = path then Some target else None)
                  edges
              in
              let visiting = path :: visiting in
              let rec loop done_paths = function
                | [] -> Ok (path :: done_paths)
                | next :: rest ->
                    let* done_paths = visit visiting done_paths next in
                    loop done_paths rest
              in
              loop done_paths nexts
          in
          let rec loop done_paths = function
            | [] -> Ok ()
            | (path, _) :: rest ->
                let* done_paths =
                  if List.mem path done_paths then Ok done_paths
                  else visit [] done_paths path
                in
                loop done_paths rest
          in
          loop [] exprs)


(* Mode trees merge over the shared tree schema-aware: group positions
   merge per key, but a leaf value is atomic. A mode that changes a shared
   length from {"px": 16} to {"em": 1.1} must replace the value — deep
   merging object leaves would retain both unit keys, and every leaf
   validator rightfully rejects that chimera, so valid themes never
   loaded. *)
let rec merge_tokens schema base override =
  match schema with
  | Leaf _ -> override
  | Group fields -> (
      match base, override with
      | Json.Object base_entries, Json.Object override_entries ->
          let rec apply entries = function
            | [] -> entries
            | (key, value) :: rest ->
                let entries =
                  match List.assoc_opt key entries, List.assoc_opt key fields with
                  | Some old, Some child_schema ->
                      (key, merge_tokens child_schema old value) :: List.remove_assoc key entries
                  | Some _, None -> (key, value) :: List.remove_assoc key entries
                  | None, _ -> entries @ [ key, value ]
                in
                apply entries rest
          in
          Json.Object (apply base_entries override_entries)
      | _ -> override)

let validate_font_asset entries =
  let* () = require_keys "assets.fonts" [ "id"; "family"; "path"; "weight"; "style" ] entries in
  let* id_json = get_required entries "id" in
  let* family_json = get_required entries "family" in
  let* path_json = get_required entries "path" in
  let* weight_json = get_required entries "weight" in
  let* style_json = get_required entries "style" in
  let* font_id = string_at "assets.fonts.id" id_json in
  let* font_family = string_at "assets.fonts.family" family_json in
  let* font_path = string_at "assets.fonts.path" path_json in
  let* font_weight = int_at "assets.fonts.weight" weight_json ~min_value:100 ~max_value:900 in
  let* font_style = string_at "assets.fonts.style" style_json in
  if not (valid_id font_id && valid_family font_family && path_safe font_path) then
    Error (Invalid_asset font_id)
  else if not (List.mem (extension font_path) [ "woff2"; "woff"; "ttf"; "otf" ]) then
    Error (Invalid_asset font_id)
  else if not (List.mem font_style [ "normal"; "italic" ]) then
    Error (Invalid_asset font_id)
  else Ok { font_id; font_family; font_path; font_weight; font_style }

let validate_image_asset entries =
  let* () = require_keys "assets.images" [ "id"; "path" ] entries in
  let* id_json = get_required entries "id" in
  let* path_json = get_required entries "path" in
  let* image_id = string_at "assets.images.id" id_json in
  let* image_path = string_at "assets.images.path" path_json in
  if not (valid_id image_id && path_safe image_path) then Error (Invalid_asset image_id)
  else if not (List.mem (extension image_path) [ "png"; "jpg"; "jpeg"; "webp" ]) then
    Error (Invalid_asset image_id)
  else Ok { image_id; image_path }

let validate_assets json =
  match json with
  | None -> Ok ([], [])
  | Some value ->
      let* entries = object_entries "assets" value in
      let* () = require_keys "assets" [ "fonts"; "images" ] entries in
      let validate_array key validate_item =
        match List.assoc_opt key entries with
        | None -> Ok []
        | Some (Json.Array values) ->
            let rec loop acc i =
              if i >= Array.length values then Ok (List.rev acc)
              else
                let* item_entries = object_entries ("assets." ^ key) values.(i) in
                let* item = validate_item item_entries in
                loop (item :: acc) (i + 1)
            in
            loop [] 0
        | Some _ -> Error (Invalid_field ("assets." ^ key))
      in
      let* fonts = validate_array "fonts" validate_font_asset in
      let* images = validate_array "images" validate_image_asset in
      let ids = List.map (fun f -> f.font_id) fonts @ List.map (fun i -> i.image_id) images in
      let rec duplicate seen = function
        | [] -> None
        | id :: rest -> if List.mem id seen then Some id else duplicate (id :: seen) rest
      in
      (match duplicate [] ids with
       | Some id -> Error (Duplicate_asset id)
       | None -> Ok (fonts, images))

let enforce_limits json =
  let nodes = ref 0 in
  let deep = ref 0 in
  let long_string = ref None in
  let rec walk depth = function
    | Json.Object entries ->
        incr nodes;
        deep := max !deep depth;
        List.iter (fun (key, value) ->
          if String.length key > 256 && !long_string = None then long_string := Some key;
          walk (depth + 1) value) entries
    | Json.Array values ->
        incr nodes;
        deep := max !deep depth;
        Array.iter (walk (depth + 1)) values
    | Json.String s ->
        incr nodes;
        if String.length s > 512 && !long_string = None then long_string := Some s
    | _ -> incr nodes
  in
  walk 0 json;
  if !nodes > 4096 then Error Document_too_large
  else if !deep > 24 then Error Document_too_deep
  else match !long_string with Some path -> Error (String_too_long path) | None -> Ok ()

let validate json =
  let* () = enforce_limits json in
  let* root = object_entries "theme" json in
  let* () = require_keys "theme" [ "specVersion"; "appearance"; "assets"; "shared"; "modes" ] root in
  let* spec = get_required root "specVersion" in
  let* spec_version = int_at "specVersion" spec ~min_value:1 ~max_value:1 in
  if spec_version <> 1 then Error (Invalid_field "specVersion")
  else
    let* appearance =
      match List.assoc_opt "appearance" root with
      | None -> Ok Adaptive
      | Some (Json.String "adaptive") -> Ok Adaptive
      | Some (Json.String "light") -> Ok Light_only
      | Some (Json.String "dark") -> Ok Dark_only
      | Some _ -> Error (Invalid_field "appearance")
    in
    let* fonts, images = validate_assets (List.assoc_opt "assets" root) in
    let asset_ids = List.map (fun f -> f.font_id) fonts @ List.map (fun i -> i.image_id) images in
    let shared =
      match List.assoc_opt "shared" root with
      | Some value -> value
      | None -> Json.Object []
    in
    let* () = validate_tokens token_schema asset_ids shared in
    let modes =
      match List.assoc_opt "modes" root with
      | Some value -> value
      | None -> Json.Object []
    in
    let* mode_entries = object_entries "modes" modes in
    let* () =
      let unknown = unknown_keys "modes" [ "light"; "dark" ] mode_entries in
      match unknown with
      | mode :: _ -> Error (Unknown_mode mode)
      | [] -> Ok ()
    in
    let mode_tree name =
      match List.assoc_opt name mode_entries with
      | Some tree -> merge_tokens token_schema shared tree
      | None -> shared
    in
    let light = mode_tree "light" in
    let dark = mode_tree "dark" in
    let* () = validate_tokens token_schema asset_ids light in
    let* () = validate_tokens token_schema asset_ids dark in
    let* () = validate_references light in
    let* () = validate_references dark in
    Ok { appearance; fonts; images; shared; light; dark }

let value_at path json =
  let rec descend value = function
    | [] -> Some value
    | key :: rest -> (
        match Json.get key value with
        | Some next -> descend next rest
        | None -> None)
  in
  descend json (String.split_on_char '.' path)
