(* Theme CSS owns global colors and dimensions. This bridge supplies
   derived application tokens and the generated native palette layers. *)

type mode =
  | Light
  | Dark

type colors = {
  background : string;
  background_raised : string;
  background_sunken : string;
  background_selected : string;
  surface_elevated : string;
  foreground : string;
  foreground_strong : string;
  foreground_muted : string;
  foreground_faint : string;
  border : string;
  border_soft : string;
  border_faint : string;
  accent : string;
  accent_hover : string;
  on_accent : string;
  active : string;
  on_active : string;
  selection : string;
  on_selection : string;
  focus_ring : string;
  danger : string;
  success : string;
  warning : string;
  overlay : string;
}

(* Typed editor/content roles promoted from stylesheet-owned custom
   properties. v1 covers the roles the reference themes customize most;
   motion roles are intentionally not represented here yet. *)
type editor = {
  link : string;
  link_hover : string;
  heading : string;
  tag_text : string;
  tag_background : string;
  tag_border : string;
  bullet : string;
  bullet_border : string;
  thread : string;
  quote_text : string;
  quote_background : string;
  quote_border : string;
  inline_code_text : string;
  inline_code_background : string;
  code_text : string;
  code_background : string;
  code_border : string;
  code_line_number : string;
  code_active_line : string;
  code_language_badge : string;
  mark_text : string;
  mark_background : string;
  checkbox_check : string;
  checkbox_border : string;
  checkbox_fill : string;
  priority : string;
  timestamp : string;
  caret : string;
  block_highlight : string;
  property_background : string;
  table_stripe : string;
  scrollbar_foreground : string;
  scrollbar_background : string;
  scrollbar_hover : string;
}

(* Scene/compositor layer behind the application canvas. Values are
   concrete resolved colors (hex, alpha-carrying when translucent).
   The renderer-owned paint kinds are exactly the ones the scene graph
   can composite; radial gradients and image wallpapers parse into the
   same typed slots but degrade to [Wallpaper_none] in hosts without a
   radial/image scene primitive rather than being approximated. *)
type wallpaper =
  | Wallpaper_none
  | Wallpaper_solid of string
  | Wallpaper_linear of (float * string) array
  | Wallpaper_radial of (float * string) array
  | Wallpaper_image of string

(* The scene is the bottom of the compositing stack: the wallpaper
   paints the window behind everything, the veil dims it, and the
   application canvas (colors.background) composites on top with
   whatever alpha it carries. *)
type scene = {
  wallpaper : wallpaper;
  veil : string option;
}

let empty_scene = { wallpaper = Wallpaper_none; veil = None }

type component = {
  surface : string;
  foreground : string;
  border : string;
  hover : string;
  selected : string;
}

type components = {
  dialog : component;
  panel : component;
  popup : component;
  menu : component;
  item_row : component;
}

type typography = {
  font_family : string;
  font_stack : string;
  code_font_family : string;
  root_text_size : string;
  line_height : string;
  title_line_height : string;
  body_letter_spacing : string;
  page_text_size : string;
  page_title_size : string;
  text_header : string;
  text_row : string;
  text_input : string;
  weight_light : int;
  weight_regular : int;
  weight_medium : int;
  weight_bold : int;
}

type snapshot = {
  mode : mode;
  colors : colors;
  components : components;
  typography : typography;
  editor : editor;
  scene : scene;
  levels : string array;
  vars : (string * string) list;
  palette_overrides : (string * string) list;
}

let typography =
  { font_family = "Inter"
  ; font_stack =
      "var(--ls-font-family, var(--lx-font-family)), sans-serif, system-ui, \
       -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, 'Helvetica Neue', \
       Arial, 'Noto Sans', serif, Apple Color Emoji, Segoe UI Emoji, Segoe UI Symbol"
  ; code_font_family = "iawriter-mono, Nitti, Menlo, Courier, monospace"
  ; root_text_size = "16px"
  ; line_height = "1.5"
  ; title_line_height = "1.3"
  ; body_letter_spacing = "normal"
  ; page_text_size = "1em"
  ; page_title_size = "36px"
  ; text_header = "0.75rem"
  ; text_row = "0.875rem"
  ; text_input = "1.25rem"
  ; weight_light = 300
  ; weight_regular = 400
  ; weight_medium = 500
  ; weight_bold = 700
  }

let colors mode =
  match mode with
  | Light ->
    { background = "#ffffff"
    ; background_raised = "#f7f7f7"
    ; background_sunken = "#eaeaea"
    ; background_selected = "#dcdcdc"
    ; surface_elevated = "#ffffff"
    ; foreground = "#433f38"
    ; foreground_strong = "#161e2e"
    ; foreground_muted = "#6f6a64"
    ; foreground_faint = "rgba(15, 20, 25, 1)"
    ; border = "#ccc"
    ; border_soft = "#e2e2e2"
    ; border_faint = "rgba(200, 200, 200, 0.3)"
    ; accent = "#106ba3"
    ; accent_hover = "#1a537c"
    ; on_accent = "#ffffff"
    ; active = "rgb(0, 105, 182)"
    ; on_active = "#00477c"
    ; selection = "#e4f2ff"
    ; on_selection = "#161e2e"
    ; focus_ring = "rgba(66, 133, 244, 0.5)"
    ; danger = "#dc2626"
    ; success = "#15803d"
    ; warning = "#a16207"
    ; overlay = "#00000066"
    }
  | Dark ->
    { background = "#002b36"
    ; background_raised = "#023643"
    ; background_sunken = "#08404f"
    ; background_selected = "#094b5a"
    ; surface_elevated = "#023643"
    ; foreground = "#a4b5b6"
    ; foreground_strong = "#dfdfdf"
    ; foreground_muted = "#8aa4a6"
    ; foreground_faint = "#93a1a1"
    ; border = "#0e5263"
    ; border_soft = "#126277"
    ; border_faint = "rgba(0, 2, 0, 0.1)"
    ; accent = "#8abbbb"
    ; accent_hover = "#d0e8e8"
    ; on_accent = "#002b36"
    ; active = "#8ec2c2"
    ; on_active = "#d0e8e8"
    ; selection = "#338fff"
    ; on_selection = "#ffffff"
    ; focus_ring = "rgba(18, 98, 119, 0.5)"
    ; danger = "#f87171"
    ; success = "#7dbb8a"
    ; warning = "#c9a86a"
    ; overlay = "#00000088"
    }

let editor_defaults (c : colors) =
  { link = c.accent
  ; link_hover = c.accent_hover
  ; heading = c.foreground_strong
  ; tag_text = c.accent
  ; tag_background = c.background_raised
  ; tag_border = c.border_soft
  ; bullet = c.foreground_muted
  ; bullet_border = c.border
  ; thread = c.border_soft
  ; quote_text = c.foreground
  ; quote_background = c.background_raised
  ; quote_border = c.border
  ; inline_code_text = c.foreground
  ; inline_code_background = c.background_sunken
  ; code_text = c.foreground
  ; code_background = c.background_sunken
  ; code_border = c.border_soft
  ; code_line_number = c.foreground_muted
  ; code_active_line = c.background_raised
  ; code_language_badge = c.background_raised
  ; mark_text = c.foreground
  ; mark_background = c.selection
  ; checkbox_check = c.on_accent
  ; checkbox_border = c.border
  ; checkbox_fill = c.accent
  ; priority = c.warning
  ; timestamp = c.foreground_muted
  ; caret = c.accent
  ; block_highlight = c.background_selected
  ; property_background = c.background_raised
  ; table_stripe = c.background_raised
  ; scrollbar_foreground = c.border
  ; scrollbar_background = c.background
  ; scrollbar_hover = c.foreground_muted
  }

(* --color-level-1..6: raised-surface ladder. Light resolves the radix
   gray steps; dark keeps the vars-classic var(--ls-<name>) chains so accent
   themes can re-theme them. *)
let levels mode =
  match mode with
  | Light ->
    [| "#f8f8f8"; "#f3f3f3"; "#ededed"; "#e8e8e8"; "#e2e2e2"; "#dbdbdb" |]
  | Dark ->
    [| "var(--ls-secondary-background-color)"
     ; "var(--ls-tertiary-background-color)"
     ; "var(--ls-quaternary-background-color)"
     ; "#195d6c"
     ; "#266c7d"
     ; "#3a7e8e"
    |]

let components (c : colors) =
  { dialog =
      { surface = c.surface_elevated
      ; foreground = c.foreground
      ; border = c.border_soft
      ; hover = c.background_sunken
      ; selected = c.background_selected
      }
  ; panel =
      { surface = c.background_raised
      ; foreground = c.foreground
      ; border = c.border_soft
      ; hover = c.background_sunken
      ; selected = c.background_selected
      }
  ; popup =
      { surface = c.surface_elevated
      ; foreground = c.foreground
      ; border = c.border
      ; hover = c.background_selected
      ; selected = c.background_selected
      }
  ; menu =
      { surface = c.surface_elevated
      ; foreground = c.foreground
      ; border = c.border_soft
      ; hover = c.background_selected
      ; selected = c.background_selected
      }
  ; item_row =
      { surface = c.background
      ; foreground = c.foreground
      ; border = c.border_soft
      ; hover = c.background_selected
      ; selected = c.background_selected
      }
  }

let application_foreground =
  "var(--lx-gray-12, var(--ls-primary-text-color, hsl(var(--foreground))))"

let application_background = "var(--ls-primary-background-color, hsl(var(--background)))"

let gray_token step =
  Printf.sprintf "var(--lx-gray-%02d, var(--rx-gray-%02d))" step step

(* Keep ANSI black and bright white distinct even on themes where the
   default text is gray-12. Ghostty owns explicit RGB and extended colors. *)
let terminal_palette mode ~resolve =
  let gray step = resolve (gray_token step) in
  let black, white = match mode with
    | Light -> gray 12, gray 10
    | Dark -> gray 10, gray 12 in
  let hues step = List.map (fun name ->
      resolve (Printf.sprintf "var(--rx-%s-%d)" name step))
      ["red"; "green"; "amber"; "blue"; "purple"; "cyan"] in
  Array.of_list ([black] @ hues 11 @ [gray 11; resolve "muted-foreground"]
                 @ hues 12 @ [white])

let faded_link_opacity = 0.8

(* canonical-only tokens: elevation/overlay, status colors, component
   slots, and the typography scale *)
let canonical_vars (c : colors) (cs : components) (t : typography) (e : editor) =
  let comp name (x : component) =
    [ "--lx-" ^ name ^ "-surface", x.surface
    ; "--lx-" ^ name ^ "-foreground", x.foreground
    ; "--lx-" ^ name ^ "-border", x.border
    ; "--lx-" ^ name ^ "-hover", x.hover
    ; "--lx-" ^ name ^ "-selected", x.selected
    ]
  in
  [ "--lx-overlay-color", c.overlay
  ; "--lx-faded-link-opacity", string_of_float faded_link_opacity
  ; "--lx-danger-color", c.danger
  ; "--lx-success-color", c.success
  ; "--lx-success-foreground", c.on_accent
  ; "--lx-warning-color", c.warning
  ; "--lx-warning-foreground", c.on_accent
  ; "--lx-font-family", t.font_family
  ; "--lx-font-stack", t.font_stack
  ; "--lx-code-font-family", t.code_font_family
  ; "--lx-root-text-size", t.root_text_size
  ; "--lx-line-height", t.line_height
  ; "--lx-title-line-height", t.title_line_height
  ; "--lx-body-letter-spacing", t.body_letter_spacing
  ; "--lx-text-page", t.page_text_size
  ; "--lx-text-title", t.page_title_size
  ; "--lx-text-header", t.text_header
  ; "--lx-text-row", t.text_row
  ; "--lx-text-input", t.text_input
  ; "--lx-weight-light", string_of_int t.weight_light
  ; "--lx-weight-regular", string_of_int t.weight_regular
  ; "--lx-weight-medium", string_of_int t.weight_medium
  ; "--lx-weight-bold", string_of_int t.weight_bold
  ]
  @ [ "--lx-editor-link", e.link
    ; "--lx-editor-link-hover", e.link_hover
    ; "--lx-editor-heading", e.heading
    ; "--lx-editor-tag-text", e.tag_text
    ; "--lx-editor-tag-background", e.tag_background
    ; "--lx-editor-tag-border", e.tag_border
    ; "--lx-editor-bullet", e.bullet
    ; "--lx-editor-bullet-border", e.bullet_border
    ; "--lx-editor-thread", e.thread
    ; "--lx-editor-quote-text", e.quote_text
    ; "--lx-editor-quote-background", e.quote_background
    ; "--lx-editor-quote-border", e.quote_border
    ; "--lx-editor-inline-code-text", e.inline_code_text
    ; "--lx-editor-inline-code-background", e.inline_code_background
    ; "--lx-editor-code-text", e.code_text
    ; "--lx-editor-code-background", e.code_background
    ; "--lx-editor-code-border", e.code_border
    ; "--lx-editor-code-line-number", e.code_line_number
    ; "--lx-editor-code-active-line", e.code_active_line
    ; "--lx-editor-code-language-badge", e.code_language_badge
    ; "--lx-editor-mark-text", e.mark_text
    ; "--lx-editor-mark-background", e.mark_background
    ; "--lx-editor-checkbox-check", e.checkbox_check
    ; "--lx-editor-checkbox-border", e.checkbox_border
    ; "--lx-editor-checkbox-fill", e.checkbox_fill
    ; "--lx-editor-priority", e.priority
    ; "--lx-editor-timestamp", e.timestamp
    ; "--lx-editor-caret", e.caret
    ; "--lx-editor-block-highlight", e.block_highlight
    ; "--lx-editor-property-background", e.property_background
    ; "--lx-editor-table-stripe", e.table_stripe
    ; "--lx-editor-scrollbar-foreground", e.scrollbar_foreground
    ; "--lx-editor-scrollbar-background", e.scrollbar_background
    ; "--lx-editor-scrollbar-hover", e.scrollbar_hover
    (* Canonical mirrors of legacy editor roles. Keeping these in the
       built-in generation means reverting a theme rewrites every slot a
       theme could have overridden instead of leaving stale inline values. *)
    (* ls_vars owns the live link alias for the built-in palette. *)
    ; "--lx-link-text-hover-color", e.link_hover
    ; "--lx-tag-text-color", e.tag_text
    ; "--ls-tag-text-color", e.tag_text
    ; "--lx-block-bullet-color", e.bullet
    ; "--lx-block-bullet-border-color", e.bullet_border
    ; "--lx-guideline-color", e.thread
    ; "--lx-page-blockquote-color", e.quote_text
    ; "--lx-page-blockquote-bg-color", e.quote_background
    ; "--lx-page-blockquote-border-color", e.quote_border
    ; "--lx-page-inline-code-color", e.inline_code_text
    ; "--lx-page-inline-code-bg-color", e.inline_code_background
    ; "--lx-code-text-color", e.code_text
    ; "--lx-code-bg-color", e.code_background
    ; "--lx-page-mark-color", e.mark_text
    ; "--lx-page-mark-bg-color", e.mark_background
    ; "--lx-page-checkbox-color", e.checkbox_check
    ; "--lx-page-checkbox-border-color", e.checkbox_border
    ; "--lx-block-highlight-color", e.block_highlight
    ; "--lx-block-properties-background-color", e.property_background
    ; "--lx-table-tr-even-background-color", e.table_stripe
    ; "--lx-scrollbar-foreground-color", e.scrollbar_foreground
    ; "--lx-scrollbar-background-color", e.scrollbar_background
    ; "--lx-scrollbar-thumb-hover-color", e.scrollbar_hover
    ]
  @ comp "dialog" cs.dialog
  @ comp "panel" cs.panel
  @ comp "popup" cs.popup
  @ comp "menu" cs.menu
  @ comp "item-row" cs.item_row

(* Canonical names refer to their stylesheet-owned source declarations. *)
let ls_vars =
  Ui_theme_css.owned_names
  |> List.filter_map (fun name ->
      if String.starts_with ~prefix:"--ls-" name then
        Some ("--lx-" ^ String.sub name 5 (String.length name - 5),
              "var(" ^ name ^ ")")
      else None)

(* cmdk mode-conditional tokens: values that differ per theme mode
   (state rings, keycap glow, the dark icon override, the chosen-row
   paint) can't ride a shared var chain — the chain resolves once.
   On web each --ls/- --lx var reference still resolves accent-aware
   through colors.css; the literal fallbacks give the native host the
   classic
   values through its existing css-var table. *)
let cmdk_vars = function
  | Light ->
    [ "--lx-cmdk-chosen-bg", "var(--ls-a-chosen-bg, #dcdcdc)"
    ; "--lx-select-active-bg", "var(--lx-gray-03)"
    ; "--lx-cmdk-icon-fg", "var(--lx-gray-12, var(--rx-gray-12))"
    ; ( "--lx-cmdk-kb-shadow"
      , "inset 0 0 0 9999px rgb(0 0 0 / 0.07), inset 0 0 0 1px \
         var(--lx-accent-03, #3b82f6)" )
    ; ( "--lx-cmdk-hover-ring"
      , "inset 0 0 0 1px var(--ls-border-color, var(--lx-gray-03, rgb(0 \
         0 0 / 0.24)))" )
    ; ( "--lx-cmdk-hover-ring-hl"
      , "inset 0 0 0 1px var(--ls-border-color, var(--lx-gray-09, rgb(0 \
         0 0 / 0.32)))" )
    ; "--kbd-glow-top", "transparent"
    ; "--kbd-glow-bottom", "rgba(0, 0, 0, 0.10)"
    ; (* settings nav item: the .active/.dark .active paint pair *)
      "--lx-nav-active", "rgb(0 0 0 / 0.1)"
    ]
  | Dark ->
    [ "--lx-cmdk-chosen-bg", "var(--ls-a-chosen-bg, #094b5a)"
    ; "--lx-select-active-bg", "var(--lx-gray-02)"
    ; "--lx-cmdk-icon-fg", "#ffffff"
    ; "--lx-cmdk-kb-shadow", "none"
    ; "--lx-cmdk-hover-ring", "none"
    ; "--lx-cmdk-hover-ring-hl", "none"
    ; "--kbd-glow-top", "rgba(255, 255, 255, 0.15)"
    ; "--kbd-glow-bottom", "rgba(0, 0, 0, 0.25)"
    ; "--lx-nav-active", "rgb(255 255 255 / 0.08)"
    ]

let checkbox_vars = function
  | Light -> ["--lx-checkbox-border", "var(--lx-gray-12, var(--ls-primary-text-color))"]
  | Dark -> ["--lx-checkbox-border", "var(--lx-gray-11, var(--ls-primary-text-color))"]

(* Workspace tab chrome is derived from the active theme's canvas surface
   in [workspace_vars_for] below (after [Contrast] is defined) so active
   and hovered tabs always stay in the theme's own hue family instead of
   clashing with neutral Radix gray steps. *)

let property_vars = function
  | Light -> ["--lx-property-overdue-fg", "var(--rx-yellow-08)"]
  | Dark -> ["--lx-property-overdue-fg", "var(--rx-yellow-10)"]

let handbook_vars = function
  | Light ->
      ["--lx-handbook-bg","var(--ls-primary-background-color)";
       "--lx-handbook-search-bg","#f1f1f1";
       "--lx-handbook-search-focus-bg","transparent";
       "--lx-handbook-search-fg","var(--lx-gray-12)";
       "--lx-handbook-heading-fg","var(--lx-gray-12)";
       "--lx-handbook-body-fg","var(--lx-gray-12)";
       "--lx-handbook-section-fg","var(--lx-gray-12)";
       "--lx-handbook-hover-bg","var(--ls-tertiary-background-color)";
       "--lx-handbook-footer-bg","var(--ls-primary-background-color)"]
  | Dark ->
      ["--lx-handbook-bg","var(--ls-tertiary-background-color)";
       "--lx-handbook-search-bg","var(--ls-primary-background-color)";
       "--lx-handbook-search-focus-bg","var(--ls-primary-background-color)";
       "--lx-handbook-search-fg","#f3f4f6";
       "--lx-handbook-heading-fg","#ffffff";
       "--lx-handbook-body-fg","#f9fafb";
       "--lx-handbook-section-fg","#f3f4f6";
       "--lx-handbook-hover-bg","var(--ls-primary-background-color)";
       "--lx-handbook-footer-bg","var(--ls-quaternary-background-color)"]

(* Global palette declarations have one owner: the authored theme CSS. *)
let stylesheet_owned_var name =
  String.starts_with ~prefix:"--rx-" name
  || List.mem name Ui_theme_css.owned_names

type css_palette = {
  root : (string * string) list;
  body : (string * string) list;
  application : (string * string) list;
}

let css_palette mode ~accent =
  let root, body, application = Ui_theme_css.vars ~dark:(mode = Dark) ~accent in
  { root = (match mode with Light -> Ui_theme_radix.light | Dark -> Ui_theme_radix.dark) @ root
  ; body; application
  }

module Contrast = struct
  (* -------------------------------------------------------------------------
     WCAG 2.1 contrast constants
     Adjusting any constant here automatically re-calibrates theme snapshots
     on startup and theme switch, with zero per-widget render-time cost.
     ------------------------------------------------------------------------- *)

  (* WCAG 2.1 AA minimum contrast ratio for normal body text. *)
  let wcag_aa_normal_text = 4.5

  (* WCAG 2.1 AA minimum contrast ratio for large text, muted UI labels,
     section headings, and icon-scale labels. *)
  let wcag_aa_large_text = 3.0

  (* WCAG 2.1 AA minimum non-text contrast ratio for borders and UI controls. *)
  let wcag_ui_component = 3.0

  (* Minimum luminance separation between adjacent surface layers. *)
  let wcag_surface_step = 1.12

  (* Minimum contrast ratio for active tab pill borders against adjacent surfaces. *)
  let wcag_tab_border = 1.35

  (* Binary-search precision when mixing a color toward the higher-contrast
     pole; 24 iterations exceeds 8-bit channel precision. *)
  let contrast_search_steps = 24

  (* Default high-contrast poles for auto-selected text on filled surfaces. *)
  let readable_light_pole = "#ffffff"
  let readable_dark_pole = "#111827"

  type rgb = { r : int; g : int; b : int }

  let clamp_byte n = Int.max 0 (Int.min 255 n)

  let hex_digit = function
    | '0' .. '9' as c -> Some (Char.code c - Char.code '0')
    | 'a' .. 'f' as c -> Some (10 + Char.code c - Char.code 'a')
    | 'A' .. 'F' as c -> Some (10 + Char.code c - Char.code 'A')
    | _ -> None

  let hex_byte s i =
    match hex_digit s.[i], hex_digit s.[i + 1] with
    | Some hi, Some lo -> Some ((hi * 16) + lo)
    | _ -> None

  let parse_hex s =
    let len = String.length s in
    if len = 4 then
      match hex_digit s.[1], hex_digit s.[2], hex_digit s.[3] with
      | Some r, Some g, Some b -> Some { r = r * 17; g = g * 17; b = b * 17 }
      | _ -> None
    else if len = 7 then
      match hex_byte s 1, hex_byte s 3, hex_byte s 5 with
      | Some r, Some g, Some b -> Some { r; g; b }
      | _ -> None
    else if len = 9 then
      match hex_byte s 1, hex_byte s 3, hex_byte s 5, hex_byte s 7 with
      | Some r, Some g, Some b, Some 255 -> Some { r; g; b }
      | _ -> None
    else None

  let parse_rgb_func s =
    let open_idx = String.index_opt s '(' in
    let close_idx = String.rindex_opt s ')' in
    match open_idx, close_idx with
    | Some o, Some c when c > o ->
        let inner = String.sub s (o + 1) (c - o - 1) |> String.trim in
        let before_slash, slash_alpha =
          match String.index_opt inner '/' with
          | Some i ->
              ( String.sub inner 0 i
              , Some (String.sub inner (i + 1) (String.length inner - i - 1) |> String.trim) )
          | None -> inner, None
        in
        let parts =
          before_slash
          |> String.map (fun ch -> if ch = ',' then ' ' else ch)
          |> String.split_on_char ' '
          |> List.filter (fun p -> p <> "")
        in
        let alpha_opaque a_str =
          let a_str = String.trim a_str in
          if String.ends_with ~suffix:"%" a_str then
            match float_of_string_opt (String.sub a_str 0 (String.length a_str - 1)) with
            | Some pct -> pct >= 99.5
            | None -> false
          else
            match float_of_string_opt a_str with
            | Some a -> a >= 0.995
            | None -> false
        in
        let rgb_of r g b =
          match float_of_string_opt r, float_of_string_opt g, float_of_string_opt b with
          | Some rf, Some gf, Some bf ->
              Some
                { r = clamp_byte (int_of_float (Float.round rf))
                ; g = clamp_byte (int_of_float (Float.round gf))
                ; b = clamp_byte (int_of_float (Float.round bf))
                }
          | _ -> None
        in
        (match parts, slash_alpha with
         | [ r; g; b ], None -> rgb_of r g b
         | [ r; g; b ], Some a when alpha_opaque a -> rgb_of r g b
         | [ r; g; b; a ], None when alpha_opaque a -> rgb_of r g b
         | _ -> None)
    | _ -> None

  let hsl_to_rgb h s l =
    let clamp01 x = Float.min 1. (Float.max 0. x) in
    let h = Float.rem h 360. /. 60. in
    let h = if h < 0. then h +. 6. else h in
    let s = clamp01 (s /. 100.) and l = clamp01 (l /. 100.) in
    let c = (1. -. Float.abs ((2. *. l) -. 1.)) *. s in
    let x = c *. (1. -. Float.abs (Float.rem h 2. -. 1.)) in
    let m = l -. (c /. 2.) in
    let r, g, b =
      if h < 1. then c, x, 0.
      else if h < 2. then x, c, 0.
      else if h < 3. then 0., c, x
      else if h < 4. then 0., x, c
      else if h < 5. then x, 0., c
      else c, 0., x
    in
    let channel v = int_of_float (Float.round ((v +. m) *. 255.)) in
    channel r, channel g, channel b

  let parse_rgb raw =
    let s = String.trim raw in
    let len = String.length s in
    if len = 0 then None
    else if s.[0] = '#' then parse_hex s
    else if
      String.starts_with ~prefix:"rgb(" s || String.starts_with ~prefix:"rgba(" s
    then parse_rgb_func s
    else None

  let hex_of_rgb { r; g; b } =
    Printf.sprintf "#%02x%02x%02x" (clamp_byte r) (clamp_byte g) (clamp_byte b)

  (* WCAG 2.1 sRGB channel linearization. *)
  let linearize channel =
    let c = float_of_int (clamp_byte channel) /. 255.0 in
    if c <= 0.03928 then c /. 12.92
    else ((c +. 0.055) /. 1.055) ** 2.4

  let relative_luminance { r; g; b } =
    (0.2126 *. linearize r)
    +. (0.7152 *. linearize g)
    +. (0.0722 *. linearize b)

  let contrast_ratio a b =
    let la = relative_luminance a in
    let lb = relative_luminance b in
    let lighter = Float.max la lb in
    let darker = Float.min la lb in
    (lighter +. 0.05) /. (darker +. 0.05)

  let contrast_ratio_css a b =
    match parse_rgb a, parse_rgb b with
    | Some ca, Some cb -> Some (contrast_ratio ca cb)
    | _ -> None

  let mix_rgb a b t =
    let lerp x y =
      clamp_byte (int_of_float (Float.round (float_of_int x +. (float_of_int (y - x) *. t))))
    in
    { r = lerp a.r b.r; g = lerp a.g b.g; b = lerp a.b b.b }

  let mix_hex a b t =
    match parse_rgb a, parse_rgb b with
    | Some ca, Some cb -> hex_of_rgb (mix_rgb ca cb t)
    | _ -> a

  let white_rgb = { r = 255; g = 255; b = 255 }
  let black_rgb = { r = 0; g = 0; b = 0 }

  let pole_for_backgrounds bgs =
    let min_contrast pole =
      List.fold_left (fun acc bg -> Float.min acc (contrast_ratio pole bg)) 21.0 bgs
    in
    if min_contrast white_rgb >= min_contrast black_rgb then white_rgb
    else black_rgb

  let ensure_against_rgb_list ~target ~backgrounds color_str =
    match parse_rgb color_str, backgrounds with
    | None, _ | _, [] -> color_str
    | Some fg, bgs ->
        let meets candidate =
          List.for_all (fun bg -> contrast_ratio candidate bg >= target) bgs
        in
        if meets fg then color_str
        else
          let pole = pole_for_backgrounds bgs in
          if not (meets pole) then hex_of_rgb pole
          else
            let rec search lo hi best step =
              if step <= 0 then hex_of_rgb best
              else
                let mid = (lo +. hi) *. 0.5 in
                let candidate = mix_rgb fg pole mid in
                if meets candidate then search lo mid candidate (step - 1)
                else search mid hi best (step - 1)
            in
            search 0.0 1.0 pole contrast_search_steps

  let ensure_contrast ~target ~background color =
    match parse_rgb background with
    | None -> color
    | Some bg -> ensure_against_rgb_list ~target ~backgrounds:[ bg ] color

  let ensure_multi_background_contrast ~target ~backgrounds color =
    let bgs = List.filter_map parse_rgb backgrounds in
    ensure_against_rgb_list ~target ~backgrounds:bgs color

  let readable_text_for_background
      ?(light = readable_light_pole)
      ?(dark = readable_dark_pole)
      ~background
      () =
    match parse_rgb background, parse_rgb light, parse_rgb dark with
    | Some bg, Some l, Some d ->
        if contrast_ratio l bg >= contrast_ratio d bg then light else dark
    | _ -> light
end

(* Canonical LUI semantic color custom properties shared by Web, Native, and
   declarative plugin UI. Channel-backed tokens follow the active stylesheet
   and accent cascade; status foregrounds are calibrated once at snapshot
   construction against WCAG 2.1 AA normal-text contrast. *)
let lui_vars (c : colors) =
  let channels =
    [ "background"; "foreground"
    ; "card"; "card-foreground"
    ; "popover"; "popover-foreground"
    ; "primary"; "primary-foreground"
    ; "secondary"; "secondary-foreground"
    ; "muted"; "muted-foreground"
    ; "accent"; "accent-foreground"
    ; "destructive"; "destructive-foreground"
    ; "input"; "ring"; "border"
    ]
  in
  let status_fg background =
    Contrast.ensure_contrast
      ~target:Contrast.wcag_aa_normal_text ~background c.on_accent
  in
  let colors =
    List.map (fun name -> "--lui-" ^ name, "hsl(var(--" ^ name ^ "))") channels
    @ [ "--lui-surface", "var(--lui-secondary)"
      ; "--lui-surface-foreground", "var(--lui-foreground)"
      ; "--lui-surface-raised", "var(--lui-card)"
      ; "--lui-surface-raised-foreground", "var(--lui-card-foreground)"
      ; "--lui-info", "var(--lui-primary)"
      ; "--lui-info-foreground", "var(--lui-primary-foreground)"
      ; "--lui-success", c.success
      ; "--lui-success-foreground", status_fg c.success
      ; "--lui-warning", c.warning
      ; "--lui-warning-foreground", status_fg c.warning
      ; "--lui-error", c.danger
      ; "--lui-error-foreground", status_fg c.danger
      ]
  in
  colors
  @ List.map (fun (name, _) ->
      "--color-" ^ String.sub name 6 (String.length name - 6),
      "var(" ^ name ^ ")") colors
  @ ["--lui-radius", "8px"]

let semantic_color_vars =
  lui_vars (colors Light)
  |> List.filter_map (fun (name, value) ->
      if String.starts_with ~prefix:"--color-" name then
        Some (String.sub name 8 (String.length name - 8), value)
      else None)

let () =
  let defined = List.sort String.compare (List.map fst semantic_color_vars) in
  let contract = List.sort String.compare Plugin_ui.semantic_colors in
  if defined <> contract then
    invalid_arg
      "Ui_theme.semantic_color_vars drifted from Plugin_ui.semantic_colors"

let semantic_color_var name = List.assoc_opt name semantic_color_vars

module Semantic = struct
  let text_primary =
    "var(--lx-gray-12, var(--ls-primary-text-color, hsl(var(--foreground))))"

  let text_secondary =
    "var(--ls-secondary-text-color, hsl(var(--muted-foreground)))"

  let text_muted = "hsl(var(--muted-foreground))"

  let text_link = "var(--lx-accent-11, var(--ls-link-text-color))"

  let text_body = "var(--ls-primary-text-color)"

  let text_strong =
    "var(--ls-title-text-color, var(--ls-primary-text-color, hsl(var(--foreground))))"

  let surface_canvas =
    "var(--ls-primary-background-color, hsl(var(--background)))"

  let surface_raised =
    "var(--ls-secondary-background-color, hsl(var(--secondary)))"

  let surface_elevated = "hsl(var(--popover))"

  let border_default = "var(--ls-border-color, hsl(var(--border)))"

  let accent = "var(--ls-active-primary-color, hsl(var(--primary)))"

  let danger = "var(--lx-danger-color, hsl(var(--destructive)))"

  let danger_bg = "var(--lx-danger-bg)"

  let danger_bg_hover = "var(--lx-danger-bg-hover)"

  let danger_text = "var(--lx-danger-text)"

  let danger_foreground = "var(--lx-danger-foreground)"

  let active_tab_bg = "var(--lx-active-tab-bg)"

  let active_tab_border = "var(--lx-active-tab-border)"

  let tab_hover_bg = "var(--lx-tab-hover-bg)"

  let success = "var(--lx-success-color)"

  let warning = "var(--lx-warning-color)"
end

(* Calibrate every semantic foreground/accent role against its paired
   surface layers using Ui_theme_contrast's WCAG 2.1 constants. Runs once
   when a snapshot is built (startup, theme switch, or portable-theme
   compilation), never during component render or paint. *)
let calibrate_colors (c : colors) : colors =
  let text_surfaces =
    [ c.background; c.background_raised; c.background_sunken; c.surface_elevated ]
  in
  let muted_surfaces =
    [ c.background; c.background_raised; c.surface_elevated ]
  in
  let accent =
    Contrast.ensure_multi_background_contrast
      ~target:Contrast.wcag_aa_large_text
      ~backgrounds:muted_surfaces c.accent
  in
  let accent_hover =
    Contrast.ensure_multi_background_contrast
      ~target:Contrast.wcag_aa_large_text
      ~backgrounds:muted_surfaces c.accent_hover
  in
  let active = c.active in
  let selection = c.selection in
  let on_accent =
    Contrast.ensure_contrast
      ~target:Contrast.wcag_aa_normal_text ~background:accent c.on_accent
  in
  let on_active =
    Contrast.ensure_contrast
      ~target:Contrast.wcag_aa_normal_text ~background:active c.on_active
  in
  let on_selection =
    Contrast.ensure_contrast
      ~target:Contrast.wcag_aa_normal_text ~background:selection c.on_selection
  in
  { c with
    foreground =
      Contrast.ensure_multi_background_contrast
        ~target:Contrast.wcag_aa_normal_text
        ~backgrounds:text_surfaces c.foreground
  ; foreground_strong =
      Contrast.ensure_multi_background_contrast
        ~target:Contrast.wcag_aa_normal_text
        ~backgrounds:text_surfaces c.foreground_strong
  ; foreground_muted =
      Contrast.ensure_multi_background_contrast
        ~target:Contrast.wcag_aa_large_text
        ~backgrounds:muted_surfaces c.foreground_muted
  ; foreground_faint =
      Contrast.ensure_multi_background_contrast
        ~target:Contrast.wcag_aa_large_text
        ~backgrounds:[ c.background; c.background_raised ] c.foreground_faint
  ; accent
  ; accent_hover
  ; on_accent
  ; on_active
  ; on_selection
  ; danger =
      Contrast.ensure_multi_background_contrast
        ~target:Contrast.wcag_aa_large_text
        ~backgrounds:muted_surfaces c.danger
  ; success =
      Contrast.ensure_multi_background_contrast
        ~target:Contrast.wcag_aa_large_text
        ~backgrounds:muted_surfaces c.success
  ; warning =
      Contrast.ensure_multi_background_contrast
        ~target:Contrast.wcag_aa_large_text
        ~backgrounds:muted_surfaces c.warning
  }

(* Theme-harmonized workspace tab tokens derived once from [c.background]
   and [c.background_raised] (split-view header) so active and hovered tabs
   stay in the active theme's hue family while satisfying
   [Contrast.wcag_surface_step] and [Contrast.wcag_tab_border]. *)
let workspace_vars_for mode (c : colors) =
  let fallback = colors mode in
  let opaque_or default candidate =
    match Contrast.parse_rgb candidate with
    | Some _ -> candidate
    | None -> default
  in
  let bg = opaque_or fallback.background c.background in
  let raised = opaque_or fallback.background_raised c.background_raised in
  let pole, bg_t, hover_t, border_t =
    match mode with
    | Dark -> "#ffffff", 0.11, 0.065, 0.28
    | Light -> "#000000", 0.065, 0.04, 0.22
  in
  let header_bgs = [ bg; raised ] in
  let tab_bg =
    Contrast.ensure_multi_background_contrast
      ~target:Contrast.wcag_surface_step
      ~backgrounds:header_bgs (Contrast.mix_hex bg pole bg_t)
  in
  let tab_hover_bg = Contrast.mix_hex bg pole hover_t in
  let tab_border =
    Contrast.ensure_multi_background_contrast ~target:Contrast.wcag_tab_border
      ~backgrounds:(tab_bg :: header_bgs)
      (Contrast.mix_hex bg pole border_t)
  in
  [ "--lx-active-tab-bg", tab_bg
  ; "--lx-tab-hover-bg", tab_hover_bg
  ; "--lx-active-tab-border", tab_border
  ]

(* Theme-invariant semantic danger palette calibrated against WCAG 2.1 AA
   so destructive actions (delete, revoke, reset) stay unmistakable across
   all built-in and custom themes. *)
let danger_vars_for mode (c : colors) =
  let bg, bg_hover, raw_text =
    match mode with
    | Light -> "#fee2e2", "#fecaca", "#b91c1c"
    | Dark -> "#451a1a", "#5f1f23", "#f87171"
  in
  let text =
    Contrast.ensure_multi_background_contrast
      ~target:Contrast.wcag_aa_normal_text
      ~backgrounds:[ c.background; c.surface_elevated; bg; bg_hover ] raw_text
  in
  let fg = Contrast.readable_text_for_background ~background:c.danger () in
  [ "--lx-danger-bg", bg
  ; "--lx-danger-bg-hover", bg_hover
  ; "--lx-danger-text", text
  ; "--lx-danger-foreground", fg
  ]

let build_base_snapshot mode =
  let c = calibrate_colors (colors mode) in
  let cs = components c in
  let e = editor_defaults c in
  { mode
  ; colors = c
  ; components = cs
  ; typography
  ; editor = e
  ; scene = empty_scene
  ; levels = levels mode
  ; vars =
      List.filter (fun (name, _) -> not (stylesheet_owned_var name))
        (ls_vars @ lui_vars c @ canonical_vars c cs
           typography e @ danger_vars_for mode c @ cmdk_vars mode
         @ checkbox_vars mode @ workspace_vars_for mode c
         @ property_vars mode @ handbook_vars mode)
  ; palette_overrides = []
  }

(* Built-in snapshots are calibrated lazily once per mode so startup and
   theme switches compute WCAG adjustments once, with zero per-widget cost. *)
let light_base_snapshot = lazy (build_base_snapshot Light)
let dark_base_snapshot = lazy (build_base_snapshot Dark)

let base_snapshot = function
  | Light -> Lazy.force light_base_snapshot
  | Dark -> Lazy.force dark_base_snapshot

(* Active portable theme generations are immutable and installed in one
   reference update. Readers either see the whole previous generation or
   the whole next generation; there is no per-variable mutation or partial
   application state. *)
type installed_theme = {
  theme_id : string;
  generation : int;
  forced_mode : mode option;
  light_snapshot : snapshot;
  dark_snapshot : snapshot;
}

let active_theme = ref None
let generation_counter = ref 0

let install_theme ~theme_id ?forced_mode ~light_snapshot ~dark_snapshot () =
  incr generation_counter;
  active_theme :=
    Some { theme_id; generation = !generation_counter; forced_mode; light_snapshot; dark_snapshot }

let clear_active_theme () = active_theme := None
let active_theme_id () = Option.map (fun theme -> theme.theme_id) !active_theme
let active_theme_generation () = Option.value (Option.map (fun theme -> theme.generation) !active_theme) ~default:0

let effective_mode requested =
  match !active_theme with
  | Some { forced_mode = Some mode; _ } -> mode
  | _ -> requested

let snapshot mode =
  match !active_theme with
  | Some theme -> (match mode with Light -> theme.light_snapshot | Dark -> theme.dark_snapshot)
  | None -> base_snapshot mode

let mode_of_string = function
  | "dark" -> Dark
  | "light" -> Light
  | other -> invalid_arg ("Ui_theme.mode_of_string: " ^ other)

let to_service (s : snapshot) : Ui_services.theme_snapshot =
  { mode = (match s.mode with Light -> "light" | Dark -> "dark")
  ; vars = s.vars
  ; palette_overrides = s.palette_overrides
  }

let apply_listeners : (string -> unit) list ref = ref []
let on_apply f = apply_listeners := f :: !apply_listeners

(* Accent palettes replace both header surfaces in CSS. Resolve those
   declarations when delivering a built-in theme, leaving portable themes
   in charge of their own calibrated canvas. *)
let workspace_palette mode accent =
  let palette = css_palette mode ~accent in
  let color name base =
    let channels = match List.assoc_opt name palette.body with
      | None -> List.assoc base palette.root
      | Some value ->
          let token, _ = Option.get (Ui_theme_vars.var_ref value) in
          List.assoc (token ^ "-hsl") palette.root in
    match String.split_on_char ' ' channels with
    | [h; s; l] ->
        let percent x = float_of_string (String.sub x 0 (String.length x - 1)) in
        let r, g, b = Contrast.hsl_to_rgb (float_of_string h) (percent s) (percent l) in
        Contrast.hex_of_rgb {r; g; b}
    | _ -> invalid_arg channels
  in
  workspace_vars_for mode
    { (colors mode) with background = color "--ls-primary-background-color" "--background";
                         background_raised = color "--ls-secondary-background-color" "--secondary" }

let applied_mode = ref None
let accent = ref "logseq"

let deliver mode =
  let snap = snapshot mode in
  let vars = match !active_theme, !accent with
    | Some _, _ | _, "logseq" -> snap.vars
    | None, name ->
        let tabs = workspace_palette mode name in
        tabs @ List.filter (fun (key, _) -> not (List.mem_assoc key tabs)) snap.vars
  in
  Ui_services.theme_apply_snapshot (to_service {snap with vars})

let valid_accent name = List.mem name Ui_theme_css.accents

let apply_accent name =
  if not (valid_accent name) then invalid_arg ("Unknown theme accent: " ^ name);
  Ui_services.doc_set_data "color" name;
  if name <> !accent then begin
    accent := name;
    Option.iter deliver !applied_mode
  end

let apply effective =
  let mode = mode_of_string effective in
  applied_mode := Some mode;
  deliver mode;
  List.iter (fun f -> f effective) !apply_listeners
