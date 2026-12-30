(** Shared visual-design tokens — the single owner of Logseq's theme
    values across web and native renderers.

    CSS owns global mode and accent declarations. Web consumes those
    stylesheets directly; native consumes [css_palette], generated from
    the same declarations and evaluated in HTML/body/application inheritance order.

    A [snapshot] carries additional application tokens. Derived names
    resolve on body so they can see the selected accent's declarations.
    [colors]/[components]/[typography]/[levels] describe the classic
    application metadata. They do not replace the CSS palette.

    Dark-mode ownership: the shared layer owns the effective mode —
    [apply] resolves it and stamps it on the delivered
    [Ui_services.theme_snapshot]. Web's [.dark]/[data-theme] toggles and
    the native ui-state theme flag are emissions of that decision (kept
    working for legacy selectors), never independent sources of truth. *)

type mode =
  | Light
  | Dark

(** Semantic color roles for one mode. Values are CSS color literals. *)
type colors = {
  background : string;
  (* Primary canvas / --ls-primary-background-color. *)
  background_raised : string;
  (* Secondary background: panels, cards, sidebar. *)
  background_sunken : string;
  (* Tertiary background: muted/inset surfaces. *)
  background_selected : string;
  (* Quaternary background: a-chosen-bg, chosen rows. *)
  surface_elevated : string;
  (* Floating surfaces: dialogs, popovers, menus. *)
  foreground : string;
  (* Primary text. *)
  foreground_strong : string;
  (* Secondary text (higher contrast than primary on classic). *)
  foreground_muted : string;
  (* De-emphasized text. *)
  foreground_faint : string;
  (* Titles / tertiary text. *)
  border : string;
  border_soft : string;
  (* Secondary border: hairlines, sidebar. *)
  border_faint : string;
  (* Tertiary border / guidelines. *)
  accent : string;
  (* Link/primary accent. *)
  accent_hover : string;
  on_accent : string;
  (* Text on accent-filled controls. *)
  active : string;
  (* Active-primary surface (selected controls). *)
  on_active : string;
  selection : string;
  on_selection : string;
  focus_ring : string;
  danger : string;
  success : string;
  warning : string;
  overlay : string;
  (* Modal scrim. *)
}

(** Typed editor/content roles promoted from legacy stylesheet variables.
    v1 intentionally covers conventional color roles used by the reference
    themes; motion roles remain documented gaps. *)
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

(** Scene/compositor layer behind the application canvas. Colors are
    concrete resolved hex values, alpha-carrying when translucent.
    Radial gradients and image wallpapers are typed but degrade to
    [Wallpaper_none] in hosts without the matching scene primitive —
    they are never approximated by a flatter paint. *)
type wallpaper =
  | Wallpaper_none
  | Wallpaper_solid of string
  | Wallpaper_linear of (float * string) array
  | Wallpaper_radial of (float * string) array
  | Wallpaper_image of string

(** Bottom of the compositing stack: the wallpaper paints the window
    behind everything, the veil dims it, and the application canvas
    (colors.background) composites on top with its own alpha. *)
type scene = {
  wallpaper : wallpaper;
  veil : string option;
}

val empty_scene : scene

(** Per-component token slots: surface/text/border plus the row-state
    backgrounds menus and lists need. *)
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

(** Typography scale — the sizes/weights the cmdk and page chrome use. *)
type typography = {
  font_family : string;
  font_stack : string;
  (* Authored family followed by platform and missing-glyph fallbacks. *)
  code_font_family : string;
  root_text_size : string;
  (* 16px document-root baseline, independent of body text size. *)
  line_height : string;
  title_line_height : string;
  body_letter_spacing : string;
  page_text_size : string;
  (* 1em — body text. *)
  page_title_size : string;
  (* 36px page titles. *)
  text_header : string;
  (* 0.75rem/12px — cmdk group headers, badges. *)
  text_row : string;
  (* 0.875rem — menu/cmdk rows. *)
  text_input : string;
  (* 1.25rem — cmdk input. *)
  weight_light : int;
  (* 300 *)
  weight_regular : int;
  (* 400 *)
  weight_medium : int;
  (* 500 *)
  weight_bold : int;
  (* 700 *)
}

type snapshot = {
  mode : mode;
  colors : colors;
  components : components;
  typography : typography;
  editor : editor;
  scene : scene;
  levels : string array;
  (* Six color levels (--color-level-1..6) — raised surface ladder. *)
  vars : (string * string) list;
  (* Derived application custom properties (see module doc). *)
  palette_overrides : (string * string) list;
  (* Explicit theme-owned replacements for source palette variables. Empty
     for the built-in generation; only validated portable themes may use it. *)
}

val typography : typography

(** Whether a variable belongs to the shared stylesheet cascade.
    Native resolves it through [css_palette]; Web keeps its CSS declaration. *)
val stylesheet_owned_var : string -> bool

(** Renderer semantic color names use the same application custom properties. *)
val semantic_color_var : string -> string option

val application_foreground : string
val application_background : string
val gray_token : int -> string
val terminal_palette : mode -> resolve:(string -> 'a) -> 'a array

val faded_link_opacity : float

(** Global CSS palette declarations for a mode and built-in accent.
    Generated from the same stylesheets consumed by Web. *)
type css_palette = {
  root : (string * string) list;
  body : (string * string) list;
  application : (string * string) list;
}

val css_palette : mode -> accent:string -> css_palette

(** WCAG 2.1 contrast constants and calibration helpers.
    All contrast targets live here as named constants so adjusting any
    threshold automatically recalculates built-in theme snapshots at startup
    and theme switch, with zero per-widget render-time computation. *)
module Contrast : sig
  (** WCAG 2.1 AA minimum contrast ratio for normal body text. *)
  val wcag_aa_normal_text : float

  (** WCAG 2.1 AA minimum contrast ratio for large text, muted UI labels,
      section headings, and icon-scale labels. *)
  val wcag_aa_large_text : float

  (** WCAG 2.1 AA minimum non-text contrast ratio for borders and UI controls. *)
  val wcag_ui_component : float

  (** Minimum luminance separation between adjacent surface layers. *)
  val wcag_surface_step : float

  (** Minimum contrast ratio for active tab pill borders against adjacent surfaces. *)
  val wcag_tab_border : float

  (** Binary-search iterations when blending toward the higher-contrast pole. *)
  val contrast_search_steps : int

  (** Default light/dark poles for auto-selected text on filled surfaces. *)
  val readable_light_pole : string
  val readable_dark_pole : string

  type rgb = { r : int; g : int; b : int }

  val hsl_to_rgb : float -> float -> float -> int * int * int
  val parse_rgb : string -> rgb option
  val hex_of_rgb : rgb -> string
  val mix_hex : string -> string -> float -> string
  val relative_luminance : rgb -> float
  val contrast_ratio : rgb -> rgb -> float
  val contrast_ratio_css : string -> string -> float option

  (** Ensure [color] achieves at least [~target] contrast against [~background].
      Unparseable CSS [var(...)] chains and already-passing colors are returned
      unchanged. *)
  val ensure_contrast : target:float -> background:string -> string -> string

  (** Ensure [color] achieves at least [~target] contrast against every
      parseable background in [~backgrounds]. *)
  val ensure_multi_background_contrast :
    target:float -> backgrounds:string list -> string -> string

  (** Pick the more readable of [~light] and [~dark] on [~background]. *)
  val readable_text_for_background :
    ?light:string -> ?dark:string -> background:string -> unit -> string
end

(** Semantic CSS variable expressions for UI components.
    Components must reference these semantic tokens instead of raw gray
    scale steps or ad-hoc alpha transparency on foreground colors. *)
module Semantic : sig
  val text_primary : string
  val text_secondary : string
  val text_muted : string
  val text_link : string
  val text_body : string
  val text_strong : string
  val surface_canvas : string
  val surface_raised : string
  val surface_elevated : string
  val border_default : string
  val accent : string
  val danger : string
  val danger_bg : string
  val danger_bg_hover : string
  val danger_text : string
  val danger_foreground : string
  val active_tab_bg : string
  val active_tab_border : string
  val tab_hover_bg : string
  val success : string
  val warning : string
end

(** Calibrate a theme's semantic colors against WCAG 2.1 contrast constants
    in [Contrast]. Runs once per theme snapshot at startup or theme switch —
    never during component render or paint. *)
val calibrate_colors : colors -> colors
val workspace_vars_for : mode -> colors -> (string * string) list

val base_snapshot : mode -> snapshot
val snapshot : mode -> snapshot

(** Immutable active-theme generation management. Installation swaps one
    reference atomically; readers never observe partial token state. *)
val install_theme :
  theme_id:string -> ?forced_mode:mode ->
  light_snapshot:snapshot -> dark_snapshot:snapshot -> unit -> unit
val clear_active_theme : unit -> unit
val active_theme_id : unit -> string option
val active_theme_generation : unit -> int
val effective_mode : mode -> mode
val editor_defaults : colors -> editor
val components : colors -> components

val mode_of_string : string -> mode

(** Wire a snapshot into the services contract. *)
val to_service : snapshot -> Ui_services.theme_snapshot

(** Deliver the snapshot for the effective mode string ("dark"/"light")
    through [Ui_services.theme_apply_snapshot]. Unknown modes raise. *)
val on_apply : (string -> unit) -> unit
val valid_accent : string -> bool
val apply_accent : string -> unit
val apply : string -> unit
