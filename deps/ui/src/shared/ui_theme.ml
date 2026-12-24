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
    ; danger = "#b91c1c"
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
    ; danger = "#d98a8a"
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

let lui_vars (c : colors) =
  let channels =
    [ "background"; "foreground"; "card"; "card-foreground"; "primary"
    ; "primary-foreground"; "secondary"; "secondary-foreground"; "accent"
    ; "accent-foreground"; "muted-foreground"; "destructive"
    ; "destructive-foreground"; "input"; "ring"; "border" ] in
  let colors =
    List.map (fun name -> "--lui-" ^ name, "hsl(var(--" ^ name ^ "))") channels
    @ [ "--lui-success", c.success
  ; "--lui-success-foreground", c.on_accent
  ; "--lui-warning", c.warning
  ; "--lui-warning-foreground", c.on_accent
  ; "--lui-error", c.danger
  ; "--lui-error-foreground", c.on_accent
  ] in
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

let semantic_color_var name = List.assoc_opt name semantic_color_vars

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
  ; "--lx-danger-foreground", c.on_accent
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

let workspace_vars = function
  | Light -> ["--lx-active-tab-border", "#000000";
              "--lx-active-tab-bg", "var(--lx-gray-03, var(--ls-tertiary-background-color))"]
  | Dark -> ["--lx-active-tab-border", "hsl(var(--primary))";
             "--lx-active-tab-bg", "var(--lx-accent-03, var(--ls-tertiary-background-color))"]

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

let base_snapshot mode =
  let c = colors mode in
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
           typography e @ cmdk_vars mode @ checkbox_vars mode @ workspace_vars mode @ property_vars mode @ handbook_vars mode)
  ; palette_overrides = []
  }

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

let apply effective =
  Ui_services.theme_apply_snapshot (to_service (snapshot (mode_of_string effective)))
