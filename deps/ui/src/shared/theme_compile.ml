(* Compile a validated portable theme document into immutable host token
   snapshots. The compiler only accepts values already validated by
   Theme_document; it resolves closed references/mixes to concrete sRGB
   colors before the snapshot reaches a renderer. *)

type compile_error =
  | Missing_reference of string
  | Invalid_compiled_value of string

type compiled = {
  forced_mode : Ui_theme.mode option;
  light_snapshot : Ui_theme.snapshot;
  dark_snapshot : Ui_theme.snapshot;
  (* Font assets the typography tokens resolve against. Paths are
     relative to the package directory; the platform package store
     registers them with the font system while the generation is
     active. *)
  fonts : Theme_document.font_asset list;
}

let error_name = function
  | Missing_reference token -> "theme-compile:missing-reference:" ^ token
  | Invalid_compiled_value path -> "theme-compile:invalid-value:" ^ path

type rgba = { r : int; g : int; b : int; a : float }

let ( let* ) = Result.bind

let clamp01 x = Float.min 1. (Float.max 0. x)

let hex_value c =
  if c >= '0' && c <= '9' then Char.code c - Char.code '0'
  else if c >= 'a' && c <= 'f' then 10 + Char.code c - Char.code 'a'
  else 10 + Char.code c - Char.code 'A'

let parse_hex s =
  let n = String.length s in
  if n < 4 || s.[0] <> '#' then None
  else
    let digit i = hex_value s.[i] in
    let pair hi lo = (digit hi * 16) + digit lo in
    let expanded =
      if n = 4 || n = 5 then
        let r = digit 1 * 17 and g = digit 2 * 17 and b = digit 3 * 17 in
        let a = if n = 5 then float_of_int (digit 4 * 17) /. 255. else 1. in
        Some { r; g; b; a }
      else if n = 7 || n = 9 then
        let r = pair 1 2 and g = pair 3 4 and b = pair 5 6 in
        let a = if n = 9 then float_of_int (pair 7 8) /. 255. else 1. in
        Some { r; g; b; a }
      else None
    in
    expanded

(* Host default snapshots carry CSS rgb()/rgba() strings for several roles
   (focus rings, faint borders). Theme documents themselves may only use
   hex, but resolving a reference to an omitted built-in role runs through
   these host strings — rejecting them here means a valid reference to a
   built-in color raises instead of resolving. *)
let parse_rgb s =
  let body prefix =
    let n = String.length s in
    let plen = String.length prefix in
    if n > plen + 1 && String.sub s 0 plen = prefix && s.[n - 1] = ')' then
      Some (String.sub s plen (n - plen - 1))
    else None
  in
  let contents =
    match body "rgba(" with
    | Some inner -> Some inner
    | None -> body "rgb("
  in
  match contents with
  | None -> None
  | Some inner -> (
      let parts = List.map String.trim (String.split_on_char ',' inner) in
      let channel part =
        match float_of_string_opt part with
        | Some n when n >= 0. && n <= 255. -> Some (int_of_float (Float.round n))
        | _ -> None
      in
      let alpha part =
        match float_of_string_opt part with
        | Some n when n >= 0. && n <= 1. -> Some n
        | _ -> None
      in
      match parts with
      | [ rp; gp; bp ] -> (
          match channel rp, channel gp, channel bp with
          | Some r, Some g, Some b -> Some { r; g; b; a = 1. }
          | _ -> None)
      | [ rp; gp; bp; ap ] -> (
          match channel rp, channel gp, channel bp, alpha ap with
          | Some r, Some g, Some b, Some a -> Some { r; g; b; a }
          | _ -> None)
      | _ -> None)

let parse_host_color s =
  match parse_hex s with
  | Some color -> Some color
  | None -> parse_rgb s

let hex_of_rgba { r; g; b; a } =
  let base = Printf.sprintf "#%02x%02x%02x" r g b in
  if a >= 0.999 then base
  else base ^ Printf.sprintf "%02x" (int_of_float (Float.round (clamp01 a *. 255.)))

let rgb_to_hsl { r; g; b; _ } =
  let rf = float_of_int r /. 255. and gf = float_of_int g /. 255. and bf = float_of_int b /. 255. in
  let maxc = Float.max rf (Float.max gf bf) and minc = Float.min rf (Float.min gf bf) in
  let l = (maxc +. minc) /. 2. in
  if maxc = minc then 0., 0., l *. 100.
  else
    let d = maxc -. minc in
    let s = if l > 0.5 then d /. (2. -. maxc -. minc) else d /. (maxc +. minc) in
    let h =
      if maxc = rf then (gf -. bf) /. d +. (if gf < bf then 6. else 0.)
      else if maxc = gf then ((bf -. rf) /. d) +. 2.
      else ((rf -. gf) /. d) +. 4.
    in
    h *. 60., s *. 100., l *. 100.

let trim_float n =
  let s = Printf.sprintf "%.4f" n in
  let rec trim i =
    if i > 0 && s.[i] = '0' then trim (i - 1)
    else if i > 0 && s.[i] = '.' then i - 1
    else i
  in
  let last = trim (String.length s - 1) in
  String.sub s 0 (last + 1)

let hsl_channels color =
  let h, s, l = rgb_to_hsl color in
  trim_float h ^ " " ^ trim_float s ^ "% " ^ trim_float l ^ "%"

let color_of_literal json =
  match json with
  | Json.String s -> parse_hex s
  | Json.Object entries when List.assoc_opt "type" entries = None ->
      let number key = Option.bind (List.assoc_opt key entries) Json.as_number in
      (match number "h", number "s", number "l" with
       | Some h, Some s, Some l ->
           let r, g, b = Ui_theme.Contrast.hsl_to_rgb h s l in
           let a = Option.value (number "alpha") ~default:1. in
           Some { r; g; b; a }
       | _ -> None)
  | _ -> None

let rec fallback_scale mode scale =
  match mode, scale with
  | Ui_theme.Light, "neutral" ->
      [| "#f8f8f8"; "#f3f3f3"; "#ededed"; "#e8e8e8"; "#e2e2e2"; "#dbdbdb"
       ; "#d1d1d1"; "#bdbdbd"; "#9f9f9f"; "#858585"; "#666666"; "#161616" |]
  | Dark, "neutral" ->
      [| "#111111"; "#181818"; "#202020"; "#282828"; "#303030"; "#3a3a3a"
       ; "#484848"; "#606060"; "#7a7a7a"; "#969696"; "#b8b8b8"; "#e5e5e5" |]
  | Light, "accent" ->
      [| "#f0f8fb"; "#dff2f7"; "#c0e5ef"; "#92d2e5"; "#63bdd8"; "#42a9c8"
       ; "#2f96b8"; "#2681a0"; "#1f6d88"; "#185d75"; "#134e63"; "#0c3c4d" |]
  | Dark, "accent" ->
      [| "#071d24"; "#082832"; "#0a3542"; "#0c4252"; "#0e5063"; "#126277"
       ; "#16748c"; "#1b87a2"; "#269db9"; "#42b5cf"; "#76ccdf"; "#b8e8f2" |]
  | Light, "neutralAlpha" | Light, "accentAlpha" | Dark, "neutralAlpha" | Dark, "accentAlpha" ->
      fallback_scale mode (if String.ends_with ~suffix:"Alpha" scale then String.sub scale 0 (String.length scale - 5) else scale)
  | _ -> fallback_scale Light "neutral"

let scale_value mode tree token =
  let scale_name, step_text =
    match String.split_on_char '.' token with
    | [ scale; step ] -> scale, step
    | [ "scales"; scale; step ] -> scale, step
    | _ -> "", ""
  in
  match int_of_string_opt step_text with
  | Some step when step >= 1 && step <= 12 ->
      let path = "scales." ^ scale_name in
      (match Theme_document.value_at path tree with
       | Some (Json.Array values) when Array.length values = 12 -> Some values.(step - 1)
       | _ ->
           let fallback = fallback_scale mode scale_name in
           if Array.length fallback = 12 then Some (Json.String fallback.(step - 1)) else None)
  | _ -> None

let semantic_fallback (base : Ui_theme.snapshot) path =
  let c = base.colors and e = base.editor in
  match path with
  | "colors.surface.canvas" -> Some c.background
  | "colors.surface.raised" -> Some c.background_raised
  | "colors.surface.sunken" -> Some c.background_sunken
  | "colors.surface.selected" -> Some c.background_selected
  | "colors.surface.elevated" -> Some c.surface_elevated
  | "colors.surface.overlay" -> Some c.overlay
  | "colors.text.primary" -> Some c.foreground
  | "colors.text.secondary" -> Some c.foreground_muted
  | "colors.text.muted" -> Some c.foreground_faint
  | "colors.text.title" -> Some c.foreground_strong
  | "colors.text.onAccent" -> Some c.on_accent
  | "colors.text.onActive" -> Some c.on_active
  | "colors.border.primary" -> Some c.border
  | "colors.border.secondary" -> Some c.border_soft
  | "colors.border.tertiary" -> Some c.border_faint
  | "colors.border.focus" -> Some c.focus_ring
  | "colors.accent.primary" -> Some c.accent
  | "colors.accent.hover" -> Some c.accent_hover
  | "colors.accent.active" -> Some c.active
  | "colors.accent.onAccent" -> Some c.on_accent
  | "colors.accent.onActive" -> Some c.on_active
  | "colors.text.sidebar" -> Some c.foreground
  | "colors.border.guide" -> Some c.border_soft
  | "colors.interaction.rest" -> Some c.accent
  | "colors.interaction.hover" -> Some c.accent_hover
  | "colors.interaction.active" -> Some c.active
  | "colors.interaction.selectionBackground" -> Some c.selection
  | "colors.interaction.selectionText" -> Some c.on_selection
  | "colors.interaction.blockHighlight" -> Some e.block_highlight
  | "colors.interaction.focusRing" -> Some c.focus_ring
  | "colors.chrome.menuHover" -> Some c.background_sunken
  | "colors.chrome.menuChosen" -> Some c.background_selected
  | "colors.chrome.icon" -> Some c.foreground_muted
  | "colors.chrome.searchIcon" -> Some c.foreground_muted
  | "colors.chrome.notificationBackground" -> Some c.surface_elevated
  | "colors.chrome.notificationText" -> Some c.foreground
  | "colors.chrome.scrollbarForeground" -> Some e.scrollbar_foreground
  | "colors.chrome.scrollbarBackground" -> Some e.scrollbar_background
  | "colors.chrome.scrollbarHover" -> Some e.scrollbar_hover
  | "colors.editor.link" -> Some e.link
  | "colors.editor.linkHover" -> Some e.link_hover
  | "colors.editor.linkRef" -> Some e.link
  | "colors.editor.linkRefHover" -> Some e.link_hover
  | "colors.editor.blockRef" -> Some e.link
  | "colors.editor.bracket" -> Some c.foreground_muted
  | "colors.editor.decoration" -> Some c.accent
  | "colors.editor.decorationHover" -> Some c.accent_hover
  | "colors.editor.heading" -> Some e.heading
  | "colors.editor.tagText" -> Some e.tag_text
  | "colors.editor.tagHover" -> Some c.accent_hover
  | "colors.editor.tagBackground" -> Some e.tag_background
  | "colors.editor.tagBorder" -> Some e.tag_border
  | "colors.editor.bullet" -> Some e.bullet
  | "colors.editor.bulletBorder" -> Some e.bullet_border
  | "colors.editor.bulletHover" -> Some e.bullet
  | "colors.editor.bulletActive" -> Some c.accent
  | "colors.editor.thread" -> Some e.thread
  | "colors.editor.quoteText" -> Some e.quote_text
  | "colors.editor.quoteBackground" -> Some e.quote_background
  | "colors.editor.quoteBorder" -> Some e.quote_border
  | "colors.editor.inlineCodeText" -> Some e.inline_code_text
  | "colors.editor.inlineCodeBackground" -> Some e.inline_code_background
  | "colors.editor.codeText" -> Some e.code_text
  | "colors.editor.codeBackground" -> Some e.code_background
  | "colors.editor.codeBorder" -> Some e.code_border
  | "colors.editor.codeLineNumber" -> Some e.code_line_number
  | "colors.editor.codeActiveLine" -> Some e.code_active_line
  | "colors.editor.codeLanguageBadge" -> Some e.code_language_badge
  | "colors.editor.markText" -> Some e.mark_text
  | "colors.editor.markBackground" -> Some e.mark_background
  | "colors.editor.checkboxCheck" -> Some e.checkbox_check
  | "colors.editor.checkboxBorder" -> Some e.checkbox_border
  | "colors.editor.checkboxFill" -> Some e.checkbox_fill
  | "colors.editor.priority" -> Some e.priority
  | "colors.editor.timestamp" -> Some e.timestamp
  | "colors.editor.caret" -> Some e.caret
  | "colors.property.keyText" -> Some c.foreground_muted
  | "colors.property.valueText" -> Some c.foreground
  | "colors.property.background" -> Some e.property_background
  | "colors.property.pageBackground" -> Some e.property_background
  | "colors.property.border" -> Some c.border_soft
  | "colors.property.pillText" -> Some c.foreground
  | "colors.property.pillBackground" -> Some c.background_sunken
  | "colors.property.pillBorder" -> Some c.border_soft
  | "colors.table.stripe" -> Some e.table_stripe
  | "colors.table.headerText" -> Some c.foreground_muted
  | "colors.table.headerBackground" -> Some c.background_raised
  | "colors.table.rowHover" -> Some c.background_sunken
  | "colors.table.resizeHandle" -> Some c.border
  | "scene.veil" -> Some c.overlay
  | _ -> None

let compile_color mode base tree json =
  let rec compile path json =
    match json with
    | Json.String _ | Json.Object _ -> (
        match color_of_literal json with
        | Some color -> Ok color
        | None -> (
            match json with
            | Json.Object entries -> (
                match List.assoc_opt "type" entries with
                | Some (Json.String "literal") -> (
                    match List.assoc_opt "value" entries with
                    | Some value -> compile (path ^ ".value") value
                    | None -> Error (Invalid_compiled_value path))
                | Some (Json.String "ref") -> (
                    match List.assoc_opt "token" entries with
                    | Some (Json.String token) ->
                        let resolved =
                          match scale_value mode tree token with
                          | Some value -> compile token value
                          | None -> (
                              match Theme_document.value_at token tree with
                              | Some value -> compile token value
                              | None -> (
                                  match semantic_fallback base token with
                                  | Some hex -> (
                                      match parse_host_color hex with
                                      | Some color -> Ok color
                                      | None -> Error (Missing_reference token))
                                  | None -> Error (Missing_reference token)))
                        in
                        resolved
                    | _ -> Error (Invalid_compiled_value path))
                | Some (Json.String "mix") -> (
                    match List.assoc_opt "color" entries, List.assoc_opt "ratio" entries with
                    | Some color_json, Some (Json.Number ratio) ->
                        let* color = compile (path ^ ".color") color_json in
                        Ok { color with a = color.a *. clamp01 ratio }
                    | _ -> Error (Invalid_compiled_value path))
                | _ -> Error (Invalid_compiled_value path))
            | _ -> Error (Invalid_compiled_value path)))
    | _ -> Error (Invalid_compiled_value path)
  in
  compile "color" json

let optional_color mode base tree path =
  match Theme_document.value_at path tree with
  | None -> Ok None
  | Some json ->
      let* color = compile_color mode base tree json in
      Ok (Some color)

let required_color_result = function
  | Ok value -> value
  | Error _ -> invalid_arg "Theme_compile: unexpected invalid color"

let length_string json =
  match json with
  | Json.Object [ unit, Json.Number n ] ->
      let n = trim_float n in
      Some (n ^ unit)
  | _ -> None

let optional_length tree path = Option.bind (Theme_document.value_at path tree) length_string

let number_string n = trim_float n

let optional_number_string tree path =
  match Theme_document.value_at path tree with
  | Some (Json.Number n) -> Some (number_string n)
  | _ -> None

let font_stack fonts json default_family default_stack =
  match json with
  | Json.Object entries ->
      let fallback =
        match List.assoc_opt "fallback" entries with
        | Some (Json.String "system-ui") -> "system-ui, sans-serif"
        | Some (Json.String "system-serif") -> "ui-serif, serif"
        | Some (Json.String "system-monospace") -> "ui-monospace, monospace"
        | Some (Json.String "serif") -> "serif"
        | Some (Json.String "monospace") -> "monospace"
        | _ -> "sans-serif"
      in
      (match List.assoc_opt "asset" entries with
       | Some (Json.String id) -> (
           match List.find_opt (fun font -> font.Theme_document.font_id = id) fonts with
           | Some font -> font.font_family, font.font_family ^ ", " ^ fallback
           | None -> fallback, fallback)
       | _ -> default_family, default_stack)
  | _ -> default_family, default_stack

let add_override overrides name value = (name, value) :: overrides
let add_color_override overrides name color = add_override overrides name (hex_of_rgba color)
let add_channel_override overrides name color = add_override overrides name (hsl_channels color)

let compile_mode mode document tree =
  let base = Ui_theme.base_snapshot mode in
  let color_opt path = optional_color mode base tree path |> required_color_result in
  let colors = base.colors in
  let editor = base.editor in
  (* Direct record fields retain their built-in strings when sparse input
     omits a role; concrete theme values are normalized hex. *)
  let hex_or default = function Some color -> hex_of_rgba color | None -> default in
  let get path = color_opt path in
  let c =
    { colors with
      background = hex_or colors.background (get "colors.surface.canvas")
    ; background_raised = hex_or colors.background_raised (get "colors.surface.raised")
    ; background_sunken = hex_or colors.background_sunken (get "colors.surface.sunken")
    ; background_selected = hex_or colors.background_selected (get "colors.surface.selected")
    ; surface_elevated = hex_or colors.surface_elevated (get "colors.surface.elevated")
    ; overlay = hex_or colors.overlay (get "colors.surface.overlay")
    ; foreground = hex_or colors.foreground (get "colors.text.primary")
    ; foreground_muted = hex_or colors.foreground_muted (get "colors.text.secondary")
    ; foreground_faint = hex_or colors.foreground_faint (get "colors.text.muted")
    ; foreground_strong = hex_or colors.foreground_strong (get "colors.text.title")
    ; border = hex_or colors.border (get "colors.border.primary")
    ; border_soft = hex_or colors.border_soft (get "colors.border.secondary")
    ; border_faint = hex_or colors.border_faint (get "colors.border.tertiary")
    ; focus_ring = hex_or colors.focus_ring (get "colors.border.focus")
    ; accent = hex_or colors.accent (get "colors.accent.primary")
    ; accent_hover = hex_or colors.accent_hover (get "colors.accent.hover")
    ; active = hex_or colors.active (get "colors.accent.active")
    ; on_accent = hex_or colors.on_accent (get "colors.accent.onAccent")
    ; on_active = hex_or colors.on_active (get "colors.accent.onActive")
    ; selection = hex_or colors.selection (get "colors.interaction.selectionBackground")
    ; on_selection = hex_or colors.on_selection (get "colors.interaction.selectionText")
    }
  in
  let e : Ui_theme.editor =
    {       link = hex_or editor.link (get "colors.editor.link")
    ; link_hover = hex_or editor.link_hover (get "colors.editor.linkHover")
    ; heading = hex_or editor.heading (get "colors.editor.heading")
    ; tag_text = hex_or editor.tag_text (get "colors.editor.tagText")
    ; tag_background = hex_or editor.tag_background (get "colors.editor.tagBackground")
    ; tag_border = hex_or editor.tag_border (get "colors.editor.tagBorder")
    ; bullet = hex_or editor.bullet (get "colors.editor.bullet")
    ; bullet_border = hex_or editor.bullet_border (get "colors.editor.bulletBorder")
    ; thread = hex_or editor.thread (get "colors.editor.thread")
    ; quote_text = hex_or editor.quote_text (get "colors.editor.quoteText")
    ; quote_background = hex_or editor.quote_background (get "colors.editor.quoteBackground")
    ; quote_border = hex_or editor.quote_border (get "colors.editor.quoteBorder")
    ; inline_code_text = hex_or editor.inline_code_text (get "colors.editor.inlineCodeText")
    ; inline_code_background = hex_or editor.inline_code_background (get "colors.editor.inlineCodeBackground")
    ; code_text = hex_or editor.code_text (get "colors.editor.codeText")
    ; code_background = hex_or editor.code_background (get "colors.editor.codeBackground")
    ; code_border = hex_or editor.code_border (get "colors.editor.codeBorder")
    ; code_line_number = hex_or editor.code_line_number (get "colors.editor.codeLineNumber")
    ; code_active_line = hex_or editor.code_active_line (get "colors.editor.codeActiveLine")
    ; code_language_badge = hex_or editor.code_language_badge (get "colors.editor.codeLanguageBadge")
    ; mark_text = hex_or editor.mark_text (get "colors.editor.markText")
    ; mark_background = hex_or editor.mark_background (get "colors.editor.markBackground")
    ; checkbox_check = hex_or editor.checkbox_check (get "colors.editor.checkboxCheck")
    ; checkbox_border = hex_or editor.checkbox_border (get "colors.editor.checkboxBorder")
    ; checkbox_fill = hex_or editor.checkbox_fill (get "colors.editor.checkboxFill")
    ; priority = hex_or editor.priority (get "colors.editor.priority")
    ; timestamp = hex_or editor.timestamp (get "colors.editor.timestamp")
    ; caret = hex_or editor.caret (get "colors.editor.caret")
    ; block_highlight = hex_or editor.block_highlight (get "colors.interaction.blockHighlight")
    ; property_background = hex_or editor.property_background (get "colors.property.background")
    ; table_stripe = hex_or editor.table_stripe (get "colors.table.stripe")
    ; scrollbar_foreground = hex_or editor.scrollbar_foreground (get "colors.chrome.scrollbarForeground")
    ; scrollbar_background = hex_or editor.scrollbar_background (get "colors.chrome.scrollbarBackground")
    ; scrollbar_hover = hex_or editor.scrollbar_hover (get "colors.chrome.scrollbarHover")
    } in
  let typography = base.typography in
  let body_family, body_stack =
    match Theme_document.value_at "typography.body.font" tree with
    | Some font_json -> font_stack document.Theme_document.fonts font_json typography.font_family typography.font_stack
    | None -> typography.font_family, typography.font_stack
  in
  let _, code_stack =
    match Theme_document.value_at "typography.code.font" tree with
    | Some font_json -> font_stack document.Theme_document.fonts font_json typography.code_font_family typography.code_font_family
    | None -> typography.code_font_family, typography.code_font_family
  in
  let t =
    { typography with
      font_family = body_family
    ; font_stack = body_stack
    ; code_font_family = code_stack
    ; page_text_size = Option.value (optional_length tree "typography.body.size") ~default:typography.page_text_size
    ; line_height = Option.value (optional_number_string tree "typography.body.lineHeight") ~default:typography.line_height
    ; title_line_height = Option.value (optional_number_string tree "typography.title.lineHeight") ~default:typography.title_line_height
    ; body_letter_spacing = Option.value (optional_length tree "typography.body.letterSpacing") ~default:typography.body_letter_spacing
    ; page_title_size = Option.value (optional_length tree "typography.title.size") ~default:typography.page_title_size
    }
  in
  let palette = ref [] in
  let lui_overrides = ref [] in
  let palette_color token name =
    match color_opt token with
    | Some color -> palette := add_color_override !palette name color
    | None -> ()
  in
  (* Keep HSL channel variables for existing callers that add slash alpha
     (e.g. hsl(var(--secondary) / 0.7)), while giving the paired --lui-*
     semantic tokens full RGBA colors so translucent custom themes keep
     their authored alpha. *)
  let palette_semantic token name =
    match color_opt token with
    | Some color ->
        palette := add_channel_override !palette ("--" ^ name) color;
        lui_overrides := add_color_override !lui_overrides ("--lui-" ^ name) color
    | None -> ()
  in
  palette_color "colors.surface.canvas" "--ls-primary-background-color";
  (* The application root background resolves var(--lx-gray-01) before
     --ls-primary-background-color, and the built-in palettes pin
     --lx-gray-01 to an opaque radix scale step — in light mode even the
     logseq accent does (var(--rx-gray-01) = #fcfcfc), where dark chains
     to --ls-primary-background-color. Without this bridge an explicitly
     compiled canvas never reaches the root background in light mode:
     a transparent canvas composite shows flat opaque near-white over the
     scene wallpaper instead of letting it through. The canvas token is
     the semantic application background, so when a theme defines it the
     compiled generation overrides --lx-gray-01 as well. *)
  palette_color "colors.surface.canvas" "--lx-gray-01";
  palette_semantic "colors.surface.canvas" "background";
  palette_color "colors.surface.raised" "--ls-secondary-background-color";
  palette_semantic "colors.surface.raised" "secondary";
  palette_color "colors.surface.sunken" "--ls-tertiary-background-color";
  palette_color "colors.surface.selected" "--ls-quaternary-background-color";
  palette_color "colors.surface.selected" "--ls-a-chosen-bg";
  palette_semantic "colors.surface.elevated" "popover";
  palette_color "colors.text.primary" "--ls-primary-text-color";
  palette_semantic "colors.text.primary" "foreground";
  palette_color "colors.text.secondary" "--ls-secondary-text-color";
  palette_semantic "colors.text.secondary" "muted-foreground";
  palette_color "colors.text.title" "--ls-title-text-color";
  palette_color "colors.text.sidebar" "--ls-left-sidebar-text-color";
  palette_color "colors.border.primary" "--ls-border-color";
  palette_semantic "colors.border.primary" "border";
  palette_color "colors.border.secondary" "--ls-secondary-border-color";
  palette_color "colors.border.tertiary" "--ls-tertiary-border-color";
  palette_color "colors.border.guide" "--ls-guideline-color";
  palette_color "colors.border.focus" "--ls-focus-ring-color";
  palette_semantic "colors.border.focus" "ring";
  palette_color "colors.accent.active" "--ls-active-primary-color";
  palette_semantic "colors.accent.primary" "primary";
  palette_semantic "colors.accent.onAccent" "primary-foreground";
  palette_color "colors.accent.primary" "--lx-accent-09";
  palette_color "colors.accent.primary" "--lx-accent-11";
  palette_color "colors.accent.hover" "--lx-accent-12";
  palette_color "colors.interaction.selectionBackground" "--ls-selection-background-color";
  palette_color "colors.interaction.selectionText" "--ls-selection-text-color";
  palette_color "colors.chrome.menuHover" "--ls-menu-hover-color";
  palette_color "colors.chrome.icon" "--ls-icon-color";
  palette_color "colors.chrome.searchIcon" "--ls-search-icon-color";
  palette_color "colors.editor.link" "--ls-link-text-color";
  palette_color "colors.editor.linkHover" "--ls-link-text-hover-color";
  palette_color "colors.editor.linkRef" "--ls-link-ref-text-color";
  palette_color "colors.editor.linkRefHover" "--ls-link-ref-text-hover-color";
  palette_color "colors.editor.blockRef" "--ls-block-ref-link-text-color";
  palette_color "colors.editor.tagText" "--ls-tag-text-color";
  palette_color "colors.editor.tagHover" "--ls-tag-text-hover-color";
  palette_color "colors.editor.bullet" "--ls-block-bullet-color";
  palette_color "colors.editor.bulletBorder" "--ls-block-bullet-border-color";
  palette_color "colors.editor.thread" "--ls-guideline-color";
  palette_color "colors.editor.quoteText" "--ls-page-blockquote-color";
  palette_color "colors.editor.quoteBackground" "--ls-page-blockquote-bg-color";
  palette_color "colors.editor.quoteBorder" "--ls-page-blockquote-border-color";
  palette_color "colors.editor.inlineCodeText" "--ls-page-inline-code-color";
  palette_color "colors.editor.inlineCodeBackground" "--ls-page-inline-code-bg-color";
  palette_color "colors.editor.markText" "--ls-page-mark-color";
  palette_color "colors.editor.markBackground" "--ls-page-mark-bg-color";
  palette_color "colors.editor.checkboxCheck" "--ls-page-checkbox-color";
  palette_color "colors.editor.checkboxBorder" "--ls-page-checkbox-border-color";
  palette_color "colors.editor.codeText" "--ls-code-text-color";
  palette_color "colors.editor.codeBackground" "--ls-code-bg-color";
  palette_color "colors.property.background" "--ls-block-properties-background-color";
  palette_color "colors.property.pageBackground" "--ls-page-properties-background-color";
  palette_color "colors.table.stripe" "--ls-table-tr-even-background-color";
  palette_color "colors.chrome.scrollbarForeground" "--ls-scrollbar-foreground-color";
  palette_color "colors.chrome.scrollbarBackground" "--ls-scrollbar-background-color";
  palette_color "colors.chrome.scrollbarHover" "--ls-scrollbar-thumb-hover-color";
  (match optional_length tree "layout.contentWidth.regular" with
   | Some value -> palette := add_override !palette "--ls-main-content-max-width" value
   | None -> ());
  (match optional_length tree "layout.contentWidth.wide" with
   | Some value -> palette := add_override !palette "--ls-main-content-max-width-wide" value
   | None -> ());
  (match optional_length tree "layout.leftSidebarWidth" with
   | Some value -> palette := add_override !palette "--ls-left-sidebar-width" value
   | None -> ());
  (match optional_length tree "shape.scrollbarWidth" with
   | Some value -> palette := add_override !palette "--ls-scrollbar-width" value
   | None -> ());
  (match optional_length tree "typography.body.size" with
   | Some value -> palette := add_override !palette "--ls-page-text-size" value
   | None -> ());
  (match optional_length tree "typography.title.size" with
   | Some value -> palette := add_override !palette "--ls-page-title-size" value
   | None -> ());
  if body_family <> typography.font_family then
    palette := add_override !palette "--ls-font-family" body_family;
  (* Scene layer: the wallpaper paint resolves to concrete colors here,
     even for the kinds the native compositor cannot yet paint — the
     snapshot keeps them typed so each host degrades honestly instead of
     guessing. *)
  let wallpaper =
    match Theme_document.value_at "scene.wallpaper.paint" tree with
    | None -> Ui_theme.Wallpaper_none
    | Some paint_json -> (
        match paint_json with
        | Json.Object entries -> (
            let stops () =
              match List.assoc_opt "stops" entries with
              | Some (Json.Array stops) ->
                  Array.to_list stops
                  |> List.filter_map (fun stop_json ->
                         match stop_json with
                         | Json.Object stop -> (
                             match List.assoc_opt "color" stop, List.assoc_opt "offset" stop with
                             | Some color_json, Some (Json.Number offset) -> (
                                 match compile_color mode base tree color_json with
                                 | Ok color -> Some (offset, hex_of_rgba color)
                                 | Error _ -> None)
                             | _ -> None)
                         | _ -> None)
                  |> Array.of_list
              | _ -> [||]
            in
            match List.assoc_opt "type" entries with
            | Some (Json.String "solid") -> (
                match List.assoc_opt "color" entries with
                | Some color_json -> (
                    match compile_color mode base tree color_json with
                    | Ok color -> Ui_theme.Wallpaper_solid (hex_of_rgba color)
                    | Error _ -> Ui_theme.Wallpaper_none)
                | None -> Ui_theme.Wallpaper_none)
            | Some (Json.String "linear-gradient") ->
                let stops = stops () in
                if Array.length stops >= 2 then Ui_theme.Wallpaper_linear stops
                else Ui_theme.Wallpaper_none
            | Some (Json.String "radial-gradient") ->
                let stops = stops () in
                if Array.length stops >= 2 then Ui_theme.Wallpaper_radial stops
                else Ui_theme.Wallpaper_none
            | Some (Json.String "image") -> (
                match List.assoc_opt "asset" entries with
                | Some (Json.String id) -> Ui_theme.Wallpaper_image id
                | _ -> Ui_theme.Wallpaper_none)
            | _ -> Ui_theme.Wallpaper_none)
        | _ -> Ui_theme.Wallpaper_none)
  in
  let veil =
    match optional_color mode base tree "scene.veil" with
    | Ok (Some color) -> Some (hex_of_rgba color)
    | _ -> None
  in
  let scene = { Ui_theme.wallpaper; veil } in
  let canonical =
    [ "--lx-editor-link", e.link; "--lx-editor-link-hover", e.link_hover
    ; "--lx-editor-heading", e.heading; "--lx-editor-tag-text", e.tag_text
    ; "--lx-editor-tag-background", e.tag_background; "--lx-editor-tag-border", e.tag_border
    ; "--lx-editor-bullet", e.bullet; "--lx-editor-bullet-border", e.bullet_border
    ; "--lx-editor-thread", e.thread; "--lx-editor-quote-text", e.quote_text
    ; "--lx-editor-quote-background", e.quote_background; "--lx-editor-quote-border", e.quote_border
    ; "--lx-editor-inline-code-text", e.inline_code_text
    ; "--lx-editor-inline-code-background", e.inline_code_background
    ; "--lx-editor-code-text", e.code_text; "--lx-editor-code-background", e.code_background
    ; "--lx-editor-code-border", e.code_border; "--lx-editor-code-line-number", e.code_line_number
    ; "--lx-editor-code-active-line", e.code_active_line; "--lx-editor-code-language-badge", e.code_language_badge
    ; "--lx-editor-mark-text", e.mark_text; "--lx-editor-mark-background", e.mark_background
    ; "--lx-editor-checkbox-check", e.checkbox_check; "--lx-editor-checkbox-border", e.checkbox_border
    ; "--lx-editor-checkbox-fill", e.checkbox_fill; "--lx-editor-priority", e.priority
    ; "--lx-editor-timestamp", e.timestamp; "--lx-editor-caret", e.caret
    ; "--lx-editor-block-highlight", e.block_highlight
    ; "--lx-editor-property-background", e.property_background
    ; "--lx-editor-table-stripe", e.table_stripe
    ; "--lx-editor-scrollbar-foreground", e.scrollbar_foreground
    ; "--lx-editor-scrollbar-background", e.scrollbar_background
    ; "--lx-editor-scrollbar-hover", e.scrollbar_hover
    ; "--lx-link-text-color", e.link; "--lx-link-text-hover-color", e.link_hover
    ; "--lx-tag-text-color", e.tag_text; "--lx-block-bullet-color", e.bullet
    ; "--lx-block-bullet-border-color", e.bullet_border; "--lx-guideline-color", e.thread
    ; "--lx-page-blockquote-color", e.quote_text; "--lx-page-blockquote-bg-color", e.quote_background
    ; "--lx-page-blockquote-border-color", e.quote_border
    ; "--lx-page-inline-code-color", e.inline_code_text
    ; "--lx-page-inline-code-bg-color", e.inline_code_background
    ; "--lx-code-text-color", e.code_text; "--lx-code-bg-color", e.code_background
    ; "--lx-page-mark-color", e.mark_text; "--lx-page-mark-bg-color", e.mark_background
    ; "--lx-page-checkbox-color", e.checkbox_check; "--lx-page-checkbox-border-color", e.checkbox_border
    ; "--lx-block-highlight-color", e.block_highlight
    ; "--lx-block-properties-background-color", e.property_background
    ; "--lx-table-tr-even-background-color", e.table_stripe
    ; "--lx-scrollbar-foreground-color", e.scrollbar_foreground
    ; "--lx-scrollbar-background-color", e.scrollbar_background
    ; "--lx-scrollbar-thumb-hover-color", e.scrollbar_hover
    ; "--lx-font-family", t.font_family; "--lx-font-stack", t.font_stack
    ; "--lx-code-font-family", t.code_font_family; "--lx-line-height", t.line_height
    ; "--lx-title-line-height", t.title_line_height; "--lx-body-letter-spacing", t.body_letter_spacing
    ; "--lx-text-page", t.page_text_size; "--lx-text-title", t.page_title_size
    ]
  in
  (* Opt-in scalar tokens without a base-generation value: the variable
     exists only when the theme document defines it, so consumers reference
     it through a var() fallback chain that costs nothing for themes that
     never set the token. *)
  let opt_in_vars =
    [ "typography.sidebarItem.size", "--lx-sidebar-item-size" ]
    |> List.filter_map (fun (path, name) ->
        match optional_length tree path with
        | Some value -> Some (name, value)
        | None -> None)
  in
  let lui_overrides = List.rev !lui_overrides in
  let workspace_vars = Ui_theme.workspace_vars_for mode c in
  let extra_vars = canonical @ lui_overrides @ workspace_vars @ opt_in_vars in
  let base_vars =
    List.filter (fun (name, _) -> not (List.mem_assoc name extra_vars)) base.vars
  in
  Ok
    ( { base with
        colors = c
      ; typography = t
      ; editor = e
      ; scene
      ; components = Ui_theme.components c
      ; vars = base_vars @ extra_vars
      ; palette_overrides = List.rev !palette
      } )

let compile document =
  let forced_mode =
    match document.Theme_document.appearance with
    | Theme_document.Adaptive -> None
    | Light_only -> Some Ui_theme.Light
    | Dark_only -> Some Ui_theme.Dark
  in
  let* light_snapshot = compile_mode Ui_theme.Light document document.Theme_document.light in
  let* dark_snapshot = compile_mode Ui_theme.Dark document document.Theme_document.dark in
  Ok { forced_mode; light_snapshot; dark_snapshot; fonts = document.Theme_document.fonts }
