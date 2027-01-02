(* Shared component recipes — ONE visual spec consumed by both the web
   and native renderers (task 4 pilot: the cmdk palette). Recipes emit
   kinds + typed props bound to Ui_theme tokens/var() chains; they own
   the visual spec that used to live in lui-overlay.css and the native
   host's class registrations.

   Colors are emitted as `var(--lx-*, fallback)` strings — the same
   chains the deleted CSS used, so web resolution is unchanged; the
   native host resolves the names it knows via its css-var/theme-slot
   table.
   Mode-conditional values (state rings, keycap glow, the dark icon
   override) ride the snapshot `vars` --lx-cmdk-* tokens: their value
   differs per theme mode, so a static string could never express
   both. *)

open Lui_elements
module P = Lui_protocol

let sv v = P.StringValue v
let iv v = P.IntValue v
let fv v = P.FloatValue v
let bv v = P.BoolValue v

(* cljs .lui-popover open/close motion (fade-in-0 zoom-in-95): every
   popover call site carries the same shorthand. *)
let popover_transition =
  "opacity 150ms ease, transform 150ms ease"

(* Match .lui-dialog CSS: fade + zoom-in-95 over 200ms. *)
let dialog_transition =
  "opacity 200ms ease-out, transform 200ms ease-out"

(* Native interpolates transparent through black. Switch the row fill
   immediately, in sync with the highlight on its projected children. *)
let block_transition =
  if Sys.backend_type = Sys.Native then "transform 0.3s ease"
  else "transform 0.3s ease, background-color 0.2s cubic-bezier(0, 1, 0, 1)"

(* Typed prop binds — see Ui_parts.Prop. *)
module Prop = Ui_parts.Prop

(* Post-mount static binds for props with no constructor argument
   (overflow, shadow, cursor, user-select, font-* on container kinds).
   Same wrap pattern as Ui_parts.pressable. *)
let with_props (binds : Prop.t list) (elem : t) : t =
 Lui_elements.custom (fun ctx parent ->
  let node = Lui_elements.mount ctx ?parent elem in
  ignore (Ui_parts.standard_kind ctx node);
  List.iter (Prop.set ctx node) binds;
  node)

let foldable_control ?key ?on_pointer_enter ?on_pointer_leave
    ?(retain_scroll_position = false) children : t =
  let attrs = ["tabindex", "0"] in
  let attrs = if retain_scroll_position then ("data-retain-scroll-position", "true") :: attrs else attrs in
  with_props [Prop.cursor `pointer] @@
  box ?key ?on_pointer_enter ?on_pointer_leave ~data_attrs:attrs
    ~foreground:"var(--ls-primary-text-color)"
    ~style_class:"ls-foldable-title-control block-control"
    ~width:22 ~height:22 ~padding:2 ~margin_top:1 ~margin_left:(-27) children

let block_bullet_color =
  "var(--lx-gray-08, var(--ls-block-bullet-color, var(--rx-gray-08)))"

let block_bullet_ring =
  "var(--lx-gray-04-alpha, var(--ls-block-bullet-border-color, var(--rx-gray-04-alpha)))"

let bullet_link_wrap ?key ?height ?margin_left children =
  with_props [Prop.line_height "1"]
    (row ?key ?height ?margin_left ~style_class:"bullet-link-wrap"
       ~display:`inline_flex ~cross:`center
       ~foreground:"var(--ls-primary-text-color)" children)

let block_bullet ?key ?(font_size = 16.) ?(opacity = 0.8) ?opacity_signal
    ?data_attrs () : t =
  (* The 0.4em dot sits inside the separate 1em hover/collapse target. *)
  let size = int_of_float (Float.round (font_size *. 0.4)) in
  box ?key ~style_class:"bullet" ~width:size ~height:size ~corner_radius:999
    ~opacity ?opacity_signal ~background:block_bullet_color
    ~transition:"transform 0.2s" ?data_attrs []

(* Application form colors belong to the shared view layer. Constructor
   arguments remain available to fields with an authored surface. *)
let form_control make ?(background = "hsl(var(--background))")
    ?(border_color = "hsl(var(--border))") ?(border_width = 1)
    ?(corner_radius = 6) =
  make background border_color border_width corner_radius

let input =
  form_control (fun background border_color border_width corner_radius ->
      Lui_elements.input ~background ~border_color ~border_width ~corner_radius)

let form_input = input ~border_color:"var(--lx-gray-07, var(--rx-gray-07))"

let text_field =
  form_control (fun background border_color border_width corner_radius ->
      Lui_elements.text_field ~background ~border_color ~border_width
        ~corner_radius)

let secure_field =
  form_control (fun background border_color border_width corner_radius ->
      Lui_elements.secure_field ~background ~border_color ~border_width
        ~corner_radius)

let search_field =
  form_control (fun background border_color border_width corner_radius ->
      Lui_elements.search_field ~background ~border_color ~border_width
        ~corner_radius)

let textarea =
  form_control (fun background border_color border_width corner_radius ->
      Lui_elements.textarea ~background ~border_color ~border_width
        ~corner_radius)

let form_textarea = textarea ~border_color:"var(--lx-gray-07, var(--rx-gray-07))"

(* Indicator borders are independent of the selected primary fill and label ink. *)
let checkbox ?key ?gap ?main ?cross ?grow ?padding ?padding_horizontal ?padding_vertical ?margin ?margin_horizontal ?margin_vertical ?margin_top ?margin_right ?margin_bottom ?margin_left ?background ?foreground ?border_color ?border_width ?corner_radius ?width ?height ?min_width ?max_width ?min_height ?max_height ?container_relative_frame ?container_relative_frame_inset ?accessibility_identifier ?accessibility_identifier_signal ?foreground_signal ?background_signal ?style_class ?data_attrs ?data_attrs_signal ?on_appear ?on_pointer_enter ?on_pointer_leave ?text ?text_signal ?checked ?checked_signal ?label ?disabled ?disabled_signal ?on_toggle ?on_context_menu ?transition (children : t list) : t =
  with_props
    [ Prop.indicator_border_color "var(--lx-checkbox-border)"
    ; Prop.checked_indicator_border_color "hsl(var(--border))" ]
    (Lui_elements.checkbox ?key ?gap ?main ?cross ?grow ?padding ?padding_horizontal ?padding_vertical ?margin ?margin_horizontal ?margin_vertical ?margin_top ?margin_right ?margin_bottom ?margin_left ?background ?foreground ?border_color ?border_width ?corner_radius ?width ?height ?min_width ?max_width ?min_height ?max_height ?container_relative_frame ?container_relative_frame_inset ?accessibility_identifier ?accessibility_identifier_signal ?foreground_signal ?background_signal ?style_class ?data_attrs ?data_attrs_signal ?on_appear ?on_pointer_enter ?on_pointer_leave ?text ?text_signal ?checked ?checked_signal ?label ?disabled ?disabled_signal ?on_toggle ?on_context_menu ?transition children)

(* Reference portals live outside the page-size root. Establish the body
   type scale once on overlay carriers, independently of page text sizing. *)
let overlay_typography element =
  with_props [ Prop.font_size "1rem"; Prop.line_height "1.5" ] element

let page_heading ?(margin_bottom=0) ~key ~value () =
  heading ~key ~level:`h1 ~as_:`H1 ~style_class:"title"
    ~font_size:"var(--ls-page-title-size, 32px)" ~line_height:"1.5"
    ~font_weight:500 ~margin:0 ~margin_bottom
    ~foreground:"var(--lx-gray-12, var(--ls-title-text-color, hsl(var(--foreground))))"
    ~value []

(* Secondary navigation links keep body text ink while fading on hover. *)
let faded_link ?key ~url ~text () =
  with_props
    [ Prop.font_size "0.875rem"; Prop.line_height "1.25rem"
    ; Prop.text_decoration "underline"
    ; Prop.opacity Ui_theme.faded_link_opacity; Prop.hover_opacity 1.
    ; Prop.hover_foreground "var(--ls-primary-text-color)" ]
    (link ?key ~url ~text ~style_class:"fade-link"
       ~foreground:"var(--ls-primary-text-color)"
       ~transition:"opacity 300ms ease"
       ~data_attrs:["style", "text-underline-offset: auto"] [])

(* Native uses the size preset only for missing dimensions. The recipe
   sets every height and the square width for icons. Web also needs the
   preset for styling and an explicit opt-out from text selection. *)
let native_buttons = Sys.backend_type = Sys.Native
let web_button_default value = if native_buttons then None else Some value

let panel_background = "var(--ls-panel-background, var(--lx-gray-02, var(--color-level-1)))"
let control_foreground = "hsl(var(--foreground) / 0.82)"
let control_secondary = "hsl(var(--foreground) / 0.66)"

(* Neutral states keep accents available for persistent selection. *)
let row_hover = "hsl(var(--foreground) / 0.065)"
let control_hover = "var(--lx-gray-04, hsl(var(--muted)))"
let control_pressed = "var(--lx-gray-06, hsl(var(--secondary)))"

let choice_feedback =
  with_props [Prop.cursor `pointer;
    Prop.hover_shadow "0 0 0 2px hsl(var(--foreground) / 0.24)";
    Prop.pressed_shadow "0 0 0 2px hsl(var(--foreground) / 0.42)"]

let row_feedback =
  with_props [Prop.cursor `pointer; Prop.hover_background row_hover;
    Prop.pressed_background control_pressed]

let select_feedback ?disabled_signal element =
  let hover = "hsl(var(--foreground) / 0.32)" in
  let feedback =
    match disabled_signal with
    | None -> with_props [Prop.hover_background control_hover; Prop.hover_border hover]
    | Some disabled ->
        fun field ->
          Ui_parts.string_prop P.HoverBackground
            ~value:(reactive (fun off -> if off then "hsl(var(--background))" else control_hover) disabled)
            (Ui_parts.string_prop P.HoverBorder
               ~value:(reactive (fun off -> if off then "hsl(var(--border))" else hover) disabled) field)
  in
  feedback (with_props [Prop.cursor `pointer; Prop.hover_foreground "hsl(var(--foreground))";
    Prop.pressed_background control_pressed; Prop.disabled_opacity 0.5] element)

let button_focus = Slot_style.make ~focus_shadow:"none" ()

let button_template =
  let typography font_size line_height font_weight =
    let font = Slot_style.typography ?user_select:(web_button_default `none)
        ~font_size ~line_height ~font_weight () in
    Slot_style.merge font (Slot_style.text_flow ~white_space:`nowrap ()) in
  let regular = typography "0.875rem" "1.25rem" 500
  and small = typography "0.8125rem" "1.125rem" 400
  and large = typography "1rem" "1.5rem" 500 in
  let template base ink hover hover_ink pressed =
    let interaction = Slot_style.make ~cursor:`pointer ~hover_background:hover
        ~hover_foreground:hover_ink ~disabled_opacity:0.5 ~pressed_opacity:pressed () in
    let style text =
      base, ink, Slot_style.merge (Slot_style.merge interaction text) button_focus in
    let normal = style regular and compact = style small and big = style large in
    let bare = base, ink, Slot_style.merge interaction button_focus in
    fun ~textless size ->
      if textless then bare else match size with `sm -> compact | `lg -> big | _ -> normal in
  let primary = template "hsl(var(--primary) / 0.9)" "hsl(var(--primary-foreground))"
      "hsl(var(--primary))" "hsl(var(--primary-foreground))" 0.9 in
  let destructive = template Ui_theme.Semantic.danger Ui_theme.Semantic.danger_foreground
      Ui_theme.Semantic.danger Ui_theme.Semantic.danger_foreground 0.85 in
  let secondary = template "hsl(var(--secondary) / 0.7)" "hsl(var(--secondary-foreground))"
      "hsl(var(--secondary))" "hsl(var(--secondary-foreground))" 0.8 in
  let outline = template "hsl(var(--background))" control_foreground
      "var(--lx-gray-03, hsl(var(--muted)))" "hsl(var(--foreground))" 1. in
  let ghost = template "transparent" "inherit"
      "hsl(var(--secondary) / 0.7)" "hsl(var(--secondary-foreground))" 0.8 in
  function
  | `default | `primary -> primary
  | `destructive -> destructive
  | `secondary -> secondary
  | `outline -> outline
  | `ghost -> ghost

let button_recipe ?(press_feedback = Fun.id) ~has_text make ?style ?key ?gap ?main ?cross ?grow ?padding ?padding_horizontal
    ?padding_vertical ?margin ?margin_horizontal ?margin_vertical ?margin_top ?margin_right ?margin_bottom ?margin_left
    ?background ?foreground ?border_color ?border_width ?corner_radius ?width ?height ?min_width
    ?max_width ?min_height ?max_height ?container_relative_frame ?container_relative_frame_inset ?accessibility_identifier ?accessibility_identifier_signal ?foreground_signal
    ?background_signal ?style_class ?data_attrs ?data_attrs_signal ?on_appear ?on_pointer_enter ?on_pointer_leave
    ~variant ~size ?text_alignment
    ?selected ?selected_signal ?autofocus ?disabled ?disabled_signal ?on_navigate ?on_press ?on_long_press ?on_press_detail ?on_pointer_down
    ?on_pointer_up ?on_context_menu ?tooltip ?tooltip_signal ?shortcut_hint ?shortcut_hint_signal ?transition (children : t list) =
  (* Native draws a leaf icon directly in its bounds. A text signal or
     child may display a label later and needs the full text defaults. *)
  let textless = native_buttons && not has_text && children = [] in
  let base, ink, defaults = button_template variant ~textless size in
  let neutral = variant = `outline || variant = `ghost in
  let ink = if neutral && not has_text && children = [] then control_secondary else ink in
  let press_feedback = if neutral && Option.is_none style then press_feedback else Fun.id in
  let h, ph, pv = match size with
    | `default -> 40,16,8
    | `sm -> 28,12,4
    | `lg -> 44,32,0
    | `icon -> 32,4,4
  in
  let default value fallback = match value with Some _ -> value | None -> Some fallback in
  let gap = if textless then gap else default gap 4 in
  let height = default height h in
  let width = match width,size with None,`icon -> Some 32 | _ -> width in
  let padding_horizontal = match padding with
    | Some _ -> padding_horizontal | None -> default padding_horizontal ph in
  let padding_vertical = match padding with
    | Some _ -> padding_vertical | None -> default padding_vertical pv in
  let background = default background base and foreground = default foreground ink in
  let border_width = default border_width (if variant=`outline then 1 else 0) in
  let border_color =
    if border_width = Some 0 then border_color
    else default border_color "hsl(var(--border))" in
  let corner_radius = default corner_radius 6 in
  let text_alignment =
    if native_buttons && children = [] then text_alignment
    else default text_alignment (if children=[] then `center else `start) in
  let transition = default transition "background-color 150ms, color 150ms" in
  let style = match style with
    | None -> defaults
    | Some custom -> Slot_style.merge defaults (Slot_style.merge custom button_focus) in
  make ?style:(Some style)
      ?key ?gap ?main ?cross ?grow ?padding ?padding_horizontal
    ?padding_vertical ?margin ?margin_horizontal ?margin_vertical ?margin_top ?margin_right ?margin_bottom ?margin_left
    ?background ?foreground ?border_color ?border_width ?corner_radius ?width ?height ?min_width
    ?max_width ?min_height ?max_height ?container_relative_frame ?container_relative_frame_inset ?accessibility_identifier ?accessibility_identifier_signal ?foreground_signal
    ?background_signal ?style_class ?data_attrs ?data_attrs_signal ?on_appear ?on_pointer_enter ?on_pointer_leave
    ?variant:(Some variant) ?text_alignment
    ?selected ?selected_signal ?autofocus ?disabled ?disabled_signal ?on_navigate ?on_press ?on_long_press ?on_press_detail ?on_pointer_down
    ?on_pointer_up ?on_context_menu ?tooltip ?tooltip_signal ?shortcut_hint ?shortcut_hint_signal ?transition children
  |> press_feedback

let neutral_press = with_props [Prop.pressed_background control_pressed]

let button ~text ?text_signal ?icon ?icon_signal ?icon_placement ?label ?label_signal ?size =
  let size = Option.value size ~default:`default in
  button_recipe ~press_feedback:neutral_press ~has_text:(text <> "" || Option.is_some text_signal)
    (Lui_elements.button ?on_frame:None ~text ?text_signal ?icon ?icon_signal ?icon_placement
       ?label ?label_signal ?accessibility_hint:None ?size:(web_button_default size))
    ~size:(size :> control_size)

(* Tones describe the outcome of an action. The host keeps the text legible
   and chooses the surface and border for the active palette. *)
let toned_button ~tone ~text ~label ?key ?accessibility_identifier ?style_class
    ?icon ?disabled_signal ?tooltip ~on_press children =
  let shades name =
    let tint step = Printf.sprintf "var(--rx-%s-%02d-alpha)" name step in
    tint 3, tint 5, tint 7 in
  let background, hover, border_color = match tone with
    | Plugin_ui.Accent ->
        "hsl(var(--primary) / 0.09)", "hsl(var(--primary) / 0.16)", "hsl(var(--primary) / 0.32)"
    | Danger -> shades "red" | Warning -> shades "amber"
    | Info -> shades "blue" | Success -> shades "green" in
  with_props [Prop.focus_shadow "inset 0 0 0 2px var(--ls-focus-ring-color)"]
    (button ~text ~label ?key ?accessibility_identifier ?style_class ?icon
       ~variant:`outline ~size:`sm ~padding_horizontal:9 ~padding_vertical:4
       ~background ~border_color ~foreground:Ui_theme.application_foreground
       ~style:(Slot_style.make ~hover_background:hover
         ~hover_foreground:Ui_theme.application_foreground ())
       ?disabled_signal ?tooltip ~on_press children)

let icon_button ~icon ?icon_signal ?icon_placement ~label ?label_signal ?size =
  let size = Option.value size ~default:`default in
  button_recipe ~press_feedback:neutral_press ~has_text:false
    (Lui_elements.icon_button ?on_frame:None ~icon ?icon_signal ?icon_placement
       ~label ?label_signal ?accessibility_hint:None ?size:(web_button_default size)) ~size

let toolbar_button ~text ?text_signal ?icon ?icon_signal ?icon_placement ?label ?label_signal ?size =
  let size = Option.value size ~default:`default in
  button_recipe ~has_text:(text <> "" || Option.is_some text_signal)
    (Lui_elements.toolbar_button ?on_frame:None ~text ?text_signal ?icon ?icon_signal ?icon_placement
       ?label ?label_signal ?accessibility_hint:None ?size:(web_button_default size))
    ~size:(size :> control_size)

let toolbar_icon_button ~icon ?icon_signal ?icon_placement ~label ?size =
  let size = Option.value size ~default:`default in
  button_recipe ~has_text:false
    (Lui_elements.toolbar_icon_button ?on_frame:None ~icon ?icon_signal ?icon_placement
       ~label ?label_signal:None ?accessibility_hint:None ?size:(web_button_default size)) ~size

let chrome_button ?(hover_foreground = Ui_theme.Semantic.text_primary) element =
  with_props [Prop.foreground Ui_theme.Semantic.text_primary; Prop.hover_foreground hover_foreground;
    Prop.opacity 0.7; Prop.hover_opacity 1.; Prop.pressed_opacity 1.] element

let tag_link_foreground =
  "var(--lx-accent-11, var(--ls-tag-text-color, hsl(var(--primary))))"

let tag_link_appearance ?(in_block = false) element =
  with_props
    [ Prop.opacity (if in_block then 1. else 0.7)
    ; Prop.hover_opacity 1.
    ; Prop.foreground tag_link_foreground
    ; Prop.hover_foreground tag_link_foreground ] element

(* Exactly one leading toolbar is interactive: the open sidebar owns it,
   otherwise the detail header does. Only the native host reserves traffic lights.
   Native titlebar insets already include the post-light gap, so callers pass
   ~padding_horizontal:0 there; web keeps the default 8. *)
let leading_toolbar ?safe_area_signal ?(padding_horizontal = 8) ~key ~in_sidebar
    ~safe_area ~state ~is_open ~controls () : t =
  reactive
    ~equal:(fun a b -> is_open a = is_open b)
    (fun value ->
      if is_open value = in_sidebar then
        Ui_parts.int_prop P.MarginLeft ?value_signal:safe_area_signal
          (row ~key ~height:48 ~min_height:48 ~cross:`center
             ~margin_left:safe_area ~padding_horizontal (controls ()))
      else spacer ~key:(key ^ "-empty") []) state

let native_performance ~label ~unavailable ~idle ~measuring ~format_fps () : t =
 Lui_elements.custom (fun ctx parent ->
  match Ui_services.native_performance () with
  | None -> Lui_elements.mount ctx ?parent (box ~display:`contents [])
  | Some service ->
    let sample = Signal.state ctx.Lui_ui.ui_scheduler (service.current ()) in
    let cancel = service.subscribe (fun value ->
      Signal.set sample value;
      Ui_services.request_flush ()) in
    Signal.on_dispose ctx.Lui_ui.ui_scope cancel;
    let source = Signal.value sample in
    Lui_elements.mount ctx ?parent (row ~key:"native-performance" ~gap:8 ~cross:`center ~padding_horizontal:8
      [ text ~key:"fps" ~accessibility_identifier:"native-performance-fps"
          ~font_size:"0.875rem" ~line_height:"1.25rem" ~white_space:`nowrap
          ~value:(reactive (fun (value : Ui_services.native_performance_sample) ->
            match value.fps with
            | Unavailable -> unavailable
            | Idle -> idle
            | Measuring -> measuring
            | Measured fps -> format_fps (Printf.sprintf "%.0f" fps)) source) []
      ; button ~key:"dialog" ~variant:`ghost ~size:`sm ~label ~text:label
          ~accessibility_identifier:"native-performance-toggle"
          ~selected:(reactive (fun (value : Ui_services.native_performance_sample) -> value.panel_open) source)
          ~on_press:(fun _ -> service.toggle_panel ()) []
      ]))

(* Post-mount reactive binds (state channels + cursor on the cmdk item
   rows). *)
let with_signal_props (binds : Prop.s list) (elem : t) : t =
 Lui_elements.custom (fun ctx parent ->
  let node = Lui_elements.mount ctx ?parent elem in
  ignore (Ui_parts.standard_kind ctx node);
  List.iter (Prop.set_signal ctx node) binds;
  node)

(* Application dialog geometry is shared by both hosts. The primitive
   owns presentation; this recipe owns the responsive card dimensions. *)
let dialog_width viewport = if viewport >= 1024. then 768. else 672.

let before_modal_mount = ref (fun () -> ())

let dialog ?key ?(gap=16) ?(padding=24) ?padding_horizontal ?padding_vertical
    ?padding_top ?padding_bottom
    ?(width=dialog_width) ?(content_sized=false) ?style_class ?data_attrs
    ?text ?description ?on_dismiss children : t =
 Lui_elements.custom (fun ctx parent ->
  !before_modal_mount ();
  let attrs = Option.value data_attrs ~default:[] in
  let data_attrs =
    if Option.is_some on_dismiss && not (List.mem_assoc "data-dismiss-on-backdrop" attrs) then
      Some (("data-dismiss-on-backdrop", "true") :: attrs)
    else data_attrs in
  let element = with_props
    (List.filter_map Fun.id
          [ Option.map Prop.padding_top padding_top
          ; Option.map Prop.padding_bottom padding_bottom ])
    (Lui_elements.dialog ?key ~transition:dialog_transition ~gap ~padding ?padding_horizontal ?padding_vertical
    ~corner_radius:8 ~background:"hsl(var(--background))" ~foreground:"inherit"
    ~border_width:1 ~border_color:"hsl(var(--border))"
    ?style_class ?data_attrs ?text ?description ?on_dismiss children) in
  if content_sized then Lui_elements.mount ctx ?parent element
  else
    let viewport = Ui_services.viewport_width_signal
      ~scheduler:ctx.Lui_ui.ui_scheduler ~scope:ctx.Lui_ui.ui_scope in
    Lui_elements.mount ctx ?parent (Ui_parts.int_prop P.WidthValue
      ~value:(reactive (fun viewport ->
        int_of_float (Float.max 0. (Float.min (width viewport) (viewport -. 32.)))) viewport)
      element))

(* -- cmdk frame ------------------------------------------------------ *)

(* Rounded clip column inside the dialog host; the host keeps
   placement via .ls-dialog-cmdk. *)
let cmdk_modal ~key children =
  with_props [ Prop.overflow `hidden ]
    (column ~key ~gap:0 ~cross:`stretch ~corner_radius:8
       ~style_class:"cp__cmdk__modal" children)

(* Palette body — data-keep-selection is a closest() contract
   (container.cljs + selection_bar.ml); position:relative anchors
   overlay children like the tooltip arrow. *)
let cmdk_palette ~key ~owner children =
  with_props
    [ Prop.position `relative; Prop.user_select `none ]
    (column ~key ~style_class:"cp__cmdk" ~cross:`stretch ~grow:1.
       ~corner_radius:8
       ~foreground:"var(--lx-gray-12, var(--ls-primary-text-color, var(--rx-gray-12)))"
       ~data_attrs:[ "data-keep-selection", "true"; "data-cmdk-owner", owner ]
       children)

(* 54px input band; the bottom hairline is an inset shadow so the row
   keeps its full 54px of content (border-box would eat 1px). *)
let cmdk_input_row ~key children =
  with_props
    [ ( Prop.shadow
          "inset 0 -1px 0 0 var(--lx-gray-07, \
           hsl(var(--border)))" )
    ]
    (row ~key ~style_class:"cp__cmdk-input-row" ~cross:`center ~gap:8
       ~height:54 ~background:"var(--lx-gray-02, #f8f8f8)" children)

let cmdk_search_input ~key ?placeholder ?placeholder_signal ?on_blur
    ~text_signal:text ~on_text () =
  with_props
    [ Prop.font_size "var(--lx-text-input)"
    ; Prop.line_height "1.75rem"
    ; Prop.border_width 0
    ; Prop.focus_shadow "none"
    ; Prop.height_auto
    ]
    (input ~key ~style_class:"cp__cmdk-search-input" ~grow:1.
       ~margin:1 ~min_height:0 ~min_width:256 ~padding:12 ~background:"transparent"
       ~foreground:
         "var(--lx-gray-12, var(--ls-primary-text-color, \
          var(--lui-c-foreground)))"
       ?placeholder ?placeholder_signal ~text_signal:text ~on_input:on_text
       ?submit_on_blur:(Option.map (fun _ -> true) on_blur) ?on_submit:on_blur [])

(* Results scroller — viewport-bounded like the cljs 65dvh block; owns
   the column children stack into (scroll children share a grid cell —
   multiple children need a single column root). A trailing spacer
   scrolls the last row clear of the hints bar. *)
let cmdk_scroller ~key ~bottom_pad children =
  with_props
    [ Prop.min_height_viewport 0.65; Prop.max_height_viewport 0.65 ]
    ((* prod scroller sits on gray-02 (#f8f8f8 / #023643 dark), measured
        off the .search-results parent *)
     scroll ~key ~orientation:`vertical ~style_class:"cp__cmdk-scroller"
       ~background:"var(--lx-gray-02, var(--rx-gray-02, #f8f8f8))"
       [ column ~key:"scroller-body" ~grow:1.
           (children
           @ [ spacer ~key:"scrollpad" ~grow:0. ~height:bottom_pad ~width:1 [] ])
       ])

(* -- cmdk groups ----------------------------------------------------- *)

(* Master fades the group borders without fading the result content. *)
let cmdk_group_hairline ~key : t =
  box ~key ~height:1 ~opacity:0.6
    ~background:
      "var(--ls-border-color, var(--lx-gray-06, hsl(var(--border))))"
    []

let cmdk_group ~key ~kind ~last_signal ~pad children =
  column ~key ~cross:`stretch ~gap:0
    ~data_attrs:[ "data-cmdk-group-kind", kind ]
    (children
    @ [ spacer ~key:"gpad" ~grow:0. ~height:pad []
      ; if_
          ~test:(reactive not last_signal)
          (cmdk_group_hairline ~key:"gline")
      ])

(* 32px header row: title toggles more/less, count is a small label,
   the "show more" link fades in on hover (its own hover channel). *)
let cmdk_group_header ~key children =
  with_props
    [ Prop.font_size "var(--lx-text-header)"; Prop.line_height "16px" ]
    (row ~key ~style_class:"cp__cmdk-group-header" ~cross:`center
       ~gap:8 ~height:32 ~padding_horizontal:12
       ~background:
         "var(--lx-gray-02, var(--ls-secondary-background-color, \
          hsl(var(--muted))))"
       ~foreground:
         "var(--lx-gray-11, var(--ls-secondary-text-color, \
          hsl(var(--muted-foreground))))"
       children)

(* Fixed insets use row padding rather than flexible spacer children. *)
let cmdk_group_title ~key ~value ~on_press : t =
  with_props [ Prop.padding_left 2 ]
    (row ~key ~gap:0
       [ with_props [ Prop.user_select `none; Prop.cursor `pointer ]
           (text ~key:"t" ~style_class:"cp__cmdk-group-title" ~font_weight:700
              ~data_attrs:["tabindex", "-1"]
              ~value ~on_press []) ])

let cmdk_group_count ~key ~value : t =
  with_props [ Prop.padding_left 6 ]
    (row ~key ~gap:0
       [ text ~key:"t" ~font_size:"0.7rem" ~corner_radius:9999 ~value [] ])

let cmdk_group_more ~key ~on_press children : t =
  Ui_parts.pressable ~on_press
    (with_props
       [ Prop.opacity 0.5
       ; Prop.hover_opacity 0.9
       ; Prop.user_select `none
       ; Prop.cursor `pointer
       ]
       (row ~key ~min_width:110 ~data_attrs:["tabindex", "-1"]
          [ row ~key:"i"
              ~cross:`center ~gap:4 children ]))

(* -- cmdk items ------------------------------------------------------ *)

(* Item row: rounded token-typed column + state-channel props the view
   binds to item signals (background/hover ring/kb shadow/cursor). The
   [data-cmdk-item] hooks are attrs only — the old cp__cmdk-item class
   dual-track is gone. The header's -4px pull becomes a relative inset
   on the header row — same pixels as the deleted negative margin. *)
let cmdk_item_row ~key ~data_attrs_signal ~background_signal ~shadow_signal
    ~hover_background_signal ~hover_ring_signal
    ~(cursor_signal : [ `default | `pointer | `text ] Signal.signal)
    ~on_press_detail ~header ~main : t =
  let children =
    (match header with Some h -> [ h ] | None -> [])
    @ [ main ]
  in
  with_signal_props
    [ Prop.s_shadow shadow_signal
    ; Prop.s_hover_background hover_background_signal
    ; Prop.s_hover_shadow hover_ring_signal
    ; Prop.s_cursor cursor_signal
    ]
    (with_props
       [ Prop.font_size "var(--lx-text-row)"
       ; Prop.line_height "1.25rem"
       ; Prop.margin_left 2
       ; Prop.margin_right 2
       ]
       (column ~key ~gap:2 ~cross:`stretch ~padding_vertical:6
          ~padding_horizontal:12 ~corner_radius:8
          ~data_attrs_signal ~background_signal ~on_press_detail children))

(* Breadcrumb header inside an item row — 32px left inset, small light
   type, single-line ellipsis. *)
let cmdk_item_header ~key children =
  (* cljs: pl-8 items-center gap-2 -mt-1 — keep badge on the crumb line *)
  with_props
    [ Prop.font_size "var(--lx-text-header)"
    ; Prop.font_weight 300
    ; Prop.line_height "16px"
    ; Prop.overflow `hidden
    ; Prop.padding_left 32
    ]
    (row ~key ~style_class:"breadcrumb" ~cross:`center
       ~gap:8 ~min_width:0 ~margin_top:(-4) ~height:16
       ~foreground:
         "var(--lx-gray-11, var(--ls-secondary-text-color, \
          hsl(var(--muted-foreground))))"
       children)

let cmdk_item_main ~key children =
  row ~key ~cross:`start ~gap:12 children

(* 20x20 rounded icon chip (cljs w-5 h-5); the glyph
   color is a mode token (white in dark like the deleted .dark rule). *)
let cmdk_icon_chip ~key children =
  row ~key ~style_class:"cmdk-item-icon" ~main:`center ~cross:`center
    ~width:20 ~min_width:20 ~height:20 ~corner_radius:4
    ~background:
      "var(--lx-gray-05, var(--ls-tertiary-background-color, \
       hsl(var(--muted))))"
    ~foreground:"var(--lx-cmdk-icon-fg)" children

let cmdk_item_body ~key children =
  column ~key ~grow:1. ~min_width:0
    ~cross:`stretch children

let cmdk_main_text ~key children =
  text ~key ~as_:`Span ~style_class:"cp__cmdk-item-main-text"
    ~font_weight:500 ~line_clamp:2 ~overflow:`hidden ~min_width:0
    ~foreground:
      "var(--lx-gray-12, var(--ls-primary-text-color, var(--lui-c-foreground)))"
    children

let cmdk_info_text ~key children =
  text ~key ~as_:`Span ~style_class:"cp__cmdk-item-info"
    ~font_size:"var(--lx-text-header)" ~line_height:"16px"
    ~foreground:
      "var(--lx-gray-11, var(--ls-secondary-text-color, hsl(var(--muted-foreground))))"
    children

let cmdk_badge ?(compact=false) ~key ~value () : t =
  text ~key ~as_:`Span
    ?height:(if compact then Some 18 else None)
    ?min_height:(if compact then Some 18 else None)
    ?max_height:(if compact then Some 18 else None)
    ~font_size:"var(--lx-text-header)" ~font_weight:500 ~line_height:"1"
    ~white_space:`nowrap ~padding_vertical:2 ~padding_horizontal:8 ~corner_radius:9999
    ~border_width:1
    ~border_color:
      "var(--lx-gray-06, var(--ls-border-color, rgb(0 0 0 / 0.12)))"
    ~background:
      "var(--lx-gray-04, var(--ls-tertiary-background-color, \
       rgb(0 0 0 / 0.08)))"
    ~foreground:
      "var(--lx-gray-11, var(--ls-secondary-text-color, \
       rgb(0 0 0 / 0.7)))"
    ~value []

(* -- cmdk shortcut keycaps -------------------------------------------- *)

(* Kbd admits only typography — the keycap chrome (20px slot, boxed
   border/bg, glow shadow) lives on a centered row wrapper. [boxed]
   mirrors .shui-key-boxed; [glow] mirrors .shui-shortcut-glow.
   [min_slot] is the 20px floor combo/separate keys get; standalone
   keycaps (tooltips) stay content-sized. Inner glyphs carry typography
   only; their semantic class must not introduce another keycap cell. *)
let shortcut_foreground ~on_primary =
  if on_primary then "hsl(var(--primary-foreground))"
  else "var(--lx-gray-12, var(--rx-gray-12))"

let styled_keycap ~key ~boxed ~glow ~min_slot ~value ~on_primary : t =
  let foreground = shortcut_foreground ~on_primary in
  let binds =
    (if boxed then
       [ ( Prop.background "var(--lx-gray-06-alpha, var(--rx-gray-06-alpha))" )
       ; Prop.corner_radius 4
       ]
       @
       (* glow replaces the 1px border (.shui-shortcut-*.shui-shortcut-glow
          kbd{box-shadow:…;border:none}) *)
       if glow then
         [ ( Prop.shadow
               "var(--kbd-glow-top) 0px 1px 0px 0px inset, \
                var(--kbd-glow-bottom) 0px -1px 0px 0px inset" )
         ]
       else
         [ Prop.border_width 1
         ; ( Prop.border_color "var(--lx-gray-06-alpha, var(--rx-gray-06-alpha))" )
         ]
     else [])
  in
  with_props binds
    (row ~key ~main:`center ~cross:`center
       (* web kbd.shui-shortcut-key: h-5 + padding 2px 4px *)
       ~height:20
       ?min_width:(if min_slot > 0 then Some min_slot else None)
       ~padding_horizontal:4
       ~foreground
       [ with_props
           [ Prop.font_size "var(--lx-text-header)"
           ; Prop.foreground foreground
           ; Prop.font_weight 400
           ; Prop.line_height "16px"
           ; Prop.letter_spacing (-0.5)
           ; Prop.white_space `nowrap
           ; (* the wrapper owns the keycap chrome — web kbd.shui-shortcut-key
                has no intrinsic box; suppress the kind default's muted
                chip + hairline so the translucent gray-06 fill shows *)
             Prop.background "transparent"
           ; (* the kbd kind's text placement reserves 6/2 ink inset
                which would stack on the wrapper's padding — zero it so
                each key measures glyph + wrapper px-1, matching web *)
             Prop.padding_horizontal 0
           ; Prop.padding_vertical 0
           ]
           (kbd
              ~style_class:(if boxed then "" else "shui-shortcut-key")
              ~value []) ])

let keycap ~key ~boxed ~glow ~min_slot ~value =
  styled_keycap ~key ~boxed ~glow ~min_slot ~value ~on_primary:false

(* 1px divider between combo keys (width 0 + no paint inside hints —
   combo just isn't used there). *)
let keycap_separator ~key : t =
  box ~key ~width:1
    ~background:"var(--lx-gray-07-alpha, var(--rx-gray-07-alpha))"
    []

(* Combo: one boxed+glowing container wrapping all keys. Glow replaces
   the border like .shui-shortcut-combo.shui-shortcut-glow (border:none);
   the surviving stylesheet still paints the same chrome, so the typed
   props below carry identical values for the native host, not a
   second paint. *)
let shortcut_combo ~key ~glow ?(natural_height = false) children : t =
  with_props
    ([ ( Prop.background "var(--lx-gray-06-alpha, var(--rx-gray-06-alpha))" )
     ; Prop.corner_radius 4
     ]
     @
     if glow then
       [ Prop.border_width 0
       ; ( Prop.shadow
             "var(--kbd-glow-top) 0px 1px 0px 0px inset, \
              var(--kbd-glow-bottom) 0px -1px 0px 0px inset" )
       ]
     else
       [ Prop.border_width 1
       ; ( Prop.border_color "var(--lx-gray-06-alpha, var(--rx-gray-06-alpha))" )
       ])
    (row ~key ~style_class:"shui-shortcut-combo" ~cross:`stretch
       ?height:(if natural_height then None else Some 20) ~gap:0 children)

(* Separate: transparent container; the glow lives on each boxed key,
   matching .shui-shortcut-separate.shui-shortcut-glow kbd (no container
   shadow in the original CSS). *)
let shortcut_separate ~key ~glow:_ children : t =
  row ~key ~style_class:"shui-shortcut-separate" ~cross:`center ~gap:4
    children

let shortcut_keycaps ~key ~style ?(glow = true) ?(natural_height = false)
    ?(on_primary = false) labels =
  let separate = style = `separate in
  let cells =
    List.concat (List.mapi (fun index label ->
      let suffix = string_of_int index in
      let cap = styled_keycap ~key:("key-" ^ suffix) ~boxed:separate
          ~glow:(separate && glow) ~min_slot:20 ~value:label ~on_primary in
      if separate || index = 0 then [cap]
      else [keycap_separator ~key:("separator-" ^ suffix); cap]) labels)
  in
  if separate then shortcut_separate ~key ~glow cells
  else shortcut_combo ~key ~glow ~natural_height cells

let shortcut_chord ~key ?data_binding children : t =
  row ~key ~style_class:"shui-shortcut-chord" ~cross:`center ~gap:8
    ?data_attrs:(match data_binding with
      | Some binding -> Some ["data-shortcut-binding", binding]
      | None -> None)
    children

(* Chord-group separator — keymap uses "->" (cljs :chord-separator);
   cmdk/help keep the default "then". Trailing () eliminates the
   optional so callers get a finished `t`. *)
let chord_separator ?(value = "then") ~key () : t =
  with_props [ Prop.opacity 0.45 ]
    (text ~key ~font_size:"0.625rem" ~value [])

(* Text-only spans for the compact header link — same typography as a
   keycap, no chrome. *)
let compact_key ~key ~value : t =
  text ~key ~as_:`Span ~font_size:"var(--lx-text-header)" ~font_weight:400
    ~line_height:"16px" ~letter_spacing:(-0.5) ~white_space:`nowrap
    ~foreground:"var(--lx-gray-12, var(--rx-gray-12))" ~value []

let shortcut_compact ~key children : t =
  row ~key ~style_class:"shui-shortcut-compact" ~cross:`center ~gap:2
    children

(* 20px shortcut slot inside an item row — the cells box is clipped at
   20px like the deleted .shui-shortcut-row > .lui-box rule. *)
let shortcut_slot ~key ~opacity_signal children : t =
  row ~key ~style_class:"shui-shortcut-row" ~cross:`center ~gap:4
    ~height:20 ~min_height:20 ~max_height:20 ~opacity_signal
    [ with_props [ Prop.overflow `hidden ]
        (box ~key:"sc-cells" ~height:20 ~max_height:20 children) ]

(* -- cmdk hints bar --------------------------------------------------- *)

(* The top rule participates in height: one-line tips use 41 points,
   action buttons use 45, and wrapped tips grow naturally. *)
let cmdk_hints_bar ~key children =
  column ~key ~style_class:"hints" ~gap:0 ~cross:`stretch
    ~background:
      "var(--lx-gray-03, var(--ls-tertiary-background-color, hsl(var(--muted))))"
    [box ~key:"hints-rule" ~height:1
       ~background:"var(--lx-gray-05, var(--ls-border-color, hsl(var(--border))))" [];
     row ~key:"hints-body" ~main:`space_between ~cross:`stretch
       ~gap:8 ~padding_vertical:8 ~padding_horizontal:12 children]

(* The tip container inherits the reference 24-point line without extra padding. *)
let cmdk_hints_inner ~key children =
  with_props
    [ Prop.font_size "var(--lx-text-row)"; Prop.line_height "1.5rem" ]
    (box ~key children)

let cmdk_hints_row ~key children =
  row ~key ~cross:`center ~gap:4
    children

let cmdk_hints_label ~key ~value : t =
  text ~key ~font_weight:500 ~value
    ~foreground:
      "var(--lx-gray-12, var(--ls-primary-text-color, \
       var(--lui-c-foreground)))"
    []

(* The tip line brightens on hover (own hover channel). *)
let cmdk_tip ~key children : t =
  with_props [ Prop.opacity 0.5; Prop.hover_opacity 1.0 ]
    (row ~key ~cross:`center ~gap:4 children)

(* Action hints retain the reference six-point trailing bleed and md breakpoint. *)
let cmdk_hints_group ~key children : t =
 Lui_elements.scoped (fun ctx ->
  let viewport=Ui_services.viewport_width_signal ~scheduler:ctx.Lui_ui.ui_scheduler
    ~scope:ctx.Lui_ui.ui_scope in
  (Ui_parts.string_prop P.DisplayValue
    ~value:(reactive (fun width -> if width>=768. then "inline-flex" else "none") viewport)
    (with_props [ Prop.position `relative; Prop.inset_right (-6.) ]
      (row ~key ~cross:`stretch ~gap:8 children))))

(* Flat 28px hint button — dims to 0.8 on hover via its own channel. *)
let cmdk_hint_button ~key ~label ~on_press children : t =
  with_props
    [ Prop.font_size "var(--lx-text-row)"
    ; Prop.opacity 0.4
    ; Prop.hover_opacity 0.8
    ; Prop.cursor `pointer
    ]
    (button ~variant:`ghost ~key ~text:"" ~label ~on_press ~height:28 ~min_height:28
       ~padding_vertical:4 ~padding_horizontal:12
       ~style_class:"cp__cmdk-hint"
       ~foreground:"var(--lx-gray-12, var(--rx-gray-12))"
       [ row ~key:"inner" ~cross:`center ~gap:4 children ])

(* -- cmdk misc -------------------------------------------------------- *)

(* "Search only: <group>" filter chip. *)
let cmdk_search_only ~key children : t =
  with_props
    [ Prop.font_size "var(--lx-text-header)"
    ; Prop.font_weight 500
    ; Prop.line_height "1rem"
    ]
    (column ~key ~opacity:0.7
       ~padding_vertical:4 ~padding_horizontal:12 children)

let cmdk_search_only_row ~key children : t =
  row ~key ~cross:`center ~gap:4
    children

(* The search-only label shares the fixed-inset recipe. *)
let cmdk_search_only_name ~key ~value : t =
  with_props [ Prop.padding_left 4 ]
    (row ~key ~gap:0 [ text ~key:"t" ~font_weight:500 ~value [] ])

let cmdk_search_only_clear ~key ~label ~on_press : t =
  button ~variant:`ghost ~key ~style_class:"cp__cmdk-search-only-clear"
    ~text:"" ~label ~on_press ~width:32 ~height:32
    ~padding:4 ~main:`center ~cross:`center
    [ with_props [ Prop.pointer_enabled false ]
        (icon ~key:"icon" ~name:(`app "x") ~point_size:16 []) ]

let cmdk_empty ~key children : t =
  box ~key ~padding:16 ~opacity:0.5
    children

(* -- tooltip ---------------------------------------------------------- *)

(* The tooltip is measured before it is made visible. It never takes
   pointer events from its trigger. *)
let tooltip_content ~key ~at ~visible children : t =
  Lui_elements.scoped (fun ctx ->
    let viewport = Ui_services.viewport_width_signal
      ~scheduler:ctx.Lui_ui.ui_scheduler ~scope:ctx.ui_scope in
    Ui_parts.int_prop P.MaxWidth
      ~value:(reactive (fun viewport ->
        int_of_float (Float.max 0. (Float.min 320. (viewport -. 12.)))) viewport)
      (with_props
        [ Prop.z_index 50
        ; Prop.position `fixed
        (* Measure with the full available width. A fixed bubble at the
           trigger can shrink to the remaining width and wrap. *)
        ; Prop.inset_left (if visible then fst at else 5.)
        ; Prop.inset_top (snd at)
        ; Prop.font_size "0.75rem"
        ; Prop.line_height "16px"
        ; Prop.pointer_enabled false
        ; Prop.shadow "0 2px 8px rgb(0 0 0 / 0.18)"
        ]
        (column ~key ~accessibility_identifier:"lui-tooltip"
           ~style_class:"ui__tooltip-content"
           ~data_attrs:[ "role", "tooltip" ]
           ~padding_horizontal:8 ~padding_vertical:4
           ~corner_radius:6 ~border_width:1 ~opacity:(if visible then 1. else 0.)
           ~border_color:"var(--lx-gray-06, hsl(var(--border)))"
           ~background:"var(--lx-gray-02, hsl(var(--popover)))"
           ~foreground:"var(--lx-gray-12, hsl(var(--popover-foreground)))"
           children)))

(* -- settings & properties recipes (task 5) ----------------------------- *)

(* Preserve mounted controls when a narrow settings form stacks its fields. *)
type form_density = [ `regular | `compact ]

let form_row ~key ~label ?(label_extra = []) ?(detail = []) ?binding_hint
    ?(density : form_density = `regular) ?min_height ~control () : t =
 Lui_elements.scoped (fun ctx ->
  let height = if density = `compact then 24 else 28 in
  let viewport = Ui_services.viewport_width_signal ~scheduler:ctx.Lui_ui.ui_scheduler
    ~scope:ctx.Lui_ui.ui_scope in
  let stacked width = width < 640. && Option.is_none binding_hint in
  Ui_parts.int_prop P.Gap
    ~value:(reactive (fun width -> if stacked width then 4 else 12) viewport)
    (Ui_parts.string_prop P.CrossAlignment
       ~value:(reactive (fun width -> if stacked width then "stretch" else "center") viewport)
    (row ~key ~accessibility_identifier:("settings-" ^ key) ~style_class:"it"
       ~min_width:0 ~min_height:(Option.value min_height ~default:height)
       ~orientation:(reactive (fun width -> if stacked width then `vertical else `horizontal) viewport)
       [ column ~key:(key ^ "-lc") ~grow:1. ~min_width:0 ~cross:`stretch ~gap:3
           (row ~key:(key ^ "-l") ~cross:`center ~min_width:0 ~min_height:height
              (label :: label_extra) :: detail)
       ; row ~key:(key ^ "-rc") ~min_width:0 ~shrink:0. ~cross:`center ~gap:12
           (Option.to_list binding_hint @ [control]) ])))

let form_label ~key ~text () : t =
  with_props [Prop.font_size "0.875rem"; Prop.font_weight 400; Prop.line_height "1.25rem"]
    (label ~key ~min_width:0 ~value:text [])

let form_desc ~key ~value : t =
  text ~key ~font_size:"0.8125rem" ~line_height:"1.125rem" ~min_width:0 ~value
    ~foreground:control_secondary []

(* The field paints first; its hit-transparent leading icon paints above the
   surface. Typed edge padding keeps text, caret, and pointer coordinates in
   the same content box on every host. Trailing controls remain in row flow. *)
let search_row ~key ?on_submit ?placeholder_signal ?radius ?(height = 26) ?(font_size = "0.8125rem") ?(pad_left = 28)
    ?pad_right ?background ?focus_background ?line_height ?(focus_shadow = "none") ?(borderless = false) ?(trailing = []) ?autofocus
    ?clear_label ?on_clear ?on_appear ?on_focus_within ?input_opacity_signal ?input_identifier ?input_data_attrs ~placeholder ~text_signal:text ~on_text () : t =
  let input_opacity element = match input_opacity_signal with
    | None -> element
    | Some value -> Ui_parts.float_prop P.Opacity ~value_signal:value element in
  let background =
    match background, borderless with
    | None, true -> Some "transparent"
    | _ -> background
  in
  let on_input = on_text in
  let clear =
    match clear_label with
    | None -> []
    | Some label ->
        [
          if_
            ~test:(reactive (fun value -> String.trim value <> "") text)
            (with_props
               [ Prop.position `absolute; Prop.inset_right 4. ]
               (icon_button ~key:"clear" ~variant:`ghost ~width:20 ~height:20
                  ~min_width:0 ~min_height:0 ~padding:4 ~label ~icon:(`app "x")
                  ~on_press:(fun _ ->
                    on_text "";
                    Option.iter (fun focus -> focus ()) on_clear)
                  []));
        ]
  in
  with_props
    [ Prop.position `relative ]
    (row ~key ~cross:`center ~gap:0 ~min_width:0 ?on_appear ?on_focus_within
       ([
          input_opacity (with_props
            ([ Prop.font_size font_size; Prop.padding_left pad_left; Prop.padding_vertical 0 ]
            @ Option.to_list (Option.map Prop.line_height line_height)
            @ Option.to_list (Option.map Prop.corner_radius radius)
            @ Option.to_list (Option.map Prop.focus_within_background focus_background)
            @ Option.to_list (Option.map Prop.padding_right pad_right)
            @
            if borderless then [ Prop.border_width 0; Prop.focus_shadow focus_shadow ]
            else [])
            (search_field ~key:"in" ~grow:1. ~min_width:0 ~height ?background
               ?style_class:
                 (Option.map (fun _ -> "ls-search-with-clear") clear_label)
               ?accessibility_identifier:input_identifier
               ?data_attrs:input_data_attrs
               ~placeholder ?placeholder_signal ?autofocus ~text_signal:text ~on_input ?on_submit []));
          with_props
            [
              Prop.position `absolute;
              Prop.inset_left (if pad_left >= 32 then 10. else 8.);
              Prop.opacity 0.5;
              Prop.pointer_enabled false;
            ]
            (box ~key:"ic" [ icon ~key:"i" ~name:(`app "search") ~size:`sm [] ]);
        ]
       @ clear @ trailing))

(* AppKit uses this same height to center its standard window buttons. *)
let window_header_height = 48

let nav_item_height = 32

let nav_item ~key ?icon_background ~data_id ~icon:icon_ ~text:label ~selected_signal:selected
    ~on_press () : t =
  with_props
    [
      Prop.hover_background row_hover;
      Prop.pressed_background control_pressed;
      Prop.focus_shadow "inset 0 0 0 2px hsl(var(--ring))";
      Prop.cursor `pointer;
      Prop.font_size "0.875rem";
      Prop.line_height "1.25rem";
      Prop.font_weight 400;
    ]
    (list_item ~key ~corner_radius:9 ~min_height:nav_item_height
       ~padding_vertical:6 ~padding_horizontal:8 ~main:`start ~cross:`center
       ~foreground:"inherit" ~style_class:"settings-menu-item"
       ~accessibility_identifier:data_id
       ~data_attrs:[ ("data-id", data_id) ]
       ~background:
         (reactive
            (fun active ->
              if active then "var(--lx-nav-active)" else "transparent")
            selected)
       ~selected_signal:selected ~on_press
       [
         row ~key:"content" ~cross:`center ~gap:8
           [
             (match icon_background with
              | None -> Icons.icon ~size:18. ~cls:"ls-nav-item-icon" icon_
              | Some background ->
                  row ~width:20 ~height:20 ~corner_radius:5 ~main:`center ~cross:`center
                    ~background ~foreground:"#ffffff"
                    [Icons.icon ~size:15. ~cls:"ls-nav-item-icon" icon_]);
             with_props [Prop.opacity 0.9]
               (Ui_parts.int_prop P.FontWeight ~value:(reactive (fun active -> if active then 600 else 400) selected)
                  (text ~key:"label" ~value:label []));
           ];
       ])

(* Pill/chip toggle — the `.shortcut-filter-pill` (9999 bordered) and
   `.secondary-tabs > button` (6px radius, 4/12 padding) shapes share one
   recipe: ghost toggle_button, checked = gray-04 fill + full opacity.
   `radius`/`pad_v`/`pad_h`/`font_size` select the variant. The kind has
   no background/opacity signal channels, so the paint rides a reactive
   rebuild on `checked`. *)
let chip_toggle ~key ~radius ~pad_v ~pad_h ~font_size ?text ?text_signal
    ~checked_signal:checked ?(off_opacity = 0.7) ?(on_border = true)
    ?(on_background =
        "var(--lx-gray-04, var(--ls-tertiary-background-color, \
         hsl(var(--muted))))") ~on_toggle () : t =
  reactive ~equal:( = ) (fun c ->
    with_props
      [ Prop.cursor `pointer
      ; Prop.font_size font_size
      ; Prop.opacity (if c then 1. else off_opacity)
      ; Prop.hover_opacity 1.
      ]
      (toggle_button ~key ~variant:`ghost ?text ?text_signal ~foreground:"inherit"
         ~checked:c ~on_toggle
         ~min_height:0 ~height:(pad_v * 2 + 14) ~padding_vertical:pad_v
         ~padding_horizontal:pad_h ~corner_radius:radius
         ~border_width:(if on_border then 1 else 0)
         ~border_color:
           "var(--lx-gray-06, var(--ls-border-color, hsl(var(--border))))"
         ~background:(if c then on_background else "transparent")
         []))
    checked

(* Round color swatch button — `.color-picker-presets .it`, the accent
   swatch, `.ls-cm-swatch` share this chrome: ghost button, fixed square,
   9999 radius; the colored dot/variant glyph is a child so "none"/"-"
   variants ride the same 30px hit area. *)
let color_swatch ~key ~size ~background ~on_press ?(selected = false)
    ?(opacity = 1.) ?hover_opacity ?border_color ?border_width ~label
    ?style_class children : t =
  with_props
    ([ Prop.cursor `pointer; Prop.opacity opacity ]
    @
    match hover_opacity with
    | Some o -> [ Prop.hover_opacity o ]
    | None -> [])
    (button ~key ~text:"" ~label ~variant:`ghost ~main:`center ~cross:`center
       ~width:size ~height:size ~min_width:size
       ~min_height:size ~padding:0 ~corner_radius:9999 ~background
       ~selected ~on_press ?border_color ?style_class
       ?border_width:(match border_color with
                      | Some _ -> Some (Option.value ~default:1 border_width)
                      | None -> None)
       children)

(* `.bottom-property-pill` — 24px rounded chip (key + ":" + value):
   gray-03 fill, inset 1px ring, nowrap. The class stays as the
   native/web hook; visuals ride typed props. *)
let property_pill ~expanded ~key ~id ~navigate children : t =
  with_props
    [ ( Prop.shadow "inset 0 0 0 1px var(--lx-gray-06, var(--ls-border-color))" )
    ; Prop.focus_shadow "inset 0 0 0 1px var(--ls-link-text-color)"
    ; Prop.font_size "0.875rem"
    ; Prop.line_height "20px"
    ; Prop.overflow `hidden
    ]
    (row ~key ~style_class:"bottom-property-pill"
       ~accessibility_identifier:id ~on_navigation_key:navigate
       ~data_attrs:["tabindex", "-1"; "data-bottom-row-nav", "true"; "data-property-nav", id]
       ~cross:(if expanded then `start else `center) ~gap:4
       ?height:(if expanded then None else Some 24)
       ~shrink:(if expanded then 1. else 0.) ~padding_vertical:2
       ~padding_horizontal:8 ~corner_radius:(if expanded then 8 else 9999) ~min_width:0
       ~background:
         "var(--lx-gray-03, var(--ls-secondary-background-color))"
       ~foreground:
         "var(--lx-gray-12, var(--ls-primary-text-color))" children)

(* Plugin card — `.lui-card` stacks children into one grid cell, so the
   whole card body arrives as a single child. position:relative keeps
   the gear menu's absolute `.menu-list` anchored to the card. *)
let plugin_card ~key ?(classes = "") child : t =
  with_props [ Prop.position `relative ]
    (card ~key ~style_class:("cp__plugins-item-card" ^ classes)
       ~corner_radius:8 ~padding:12 ~min_width:256 ~border_width:1
       ~border_color:
         "var(--lx-gray-06, var(--ls-border-color, hsl(var(--border))))"
       ~data_attrs:[ "style", "width:calc(50% - 0.5rem);box-sizing:border-box" ]
       [ child ])

let option_card ~key ~thumbnail ~label ?identifier
    ?on_navigate ?(width = 92) ?(height = 63) ?disabled
    ~selected_signal:selected ~on_press () : t =
  let feedback = if disabled = Some true then Fun.id else choice_feedback in
  feedback @@ with_props
    [ Prop.height_auto; Prop.hover_opacity 1.; Prop.cursor `pointer
    ; Prop.focus_shadow "0 0 0 2px hsl(var(--background)), 0 0 0 4px hsl(var(--ring))"
    ; Prop.hover_background "transparent"; Prop.selected_background "transparent" ]
    (button ~key ~text:"" ~label ~variant:`ghost ~on_press ?on_navigate ?disabled
       ?accessibility_identifier:identifier
       ~data_attrs:(reactive (fun active ->
          ["tabindex", if active || Option.is_none on_navigate then "0" else "-1"]) selected)
       ~selected_signal:selected ~background:"transparent" ~corner_radius:8
       ~foreground:"hsl(var(--foreground))" ~width ~min_height:(height + 22) ~padding:0
       [ column ~key:"c" ~cross:`center ~gap:6 ~width
           [ with_props [Prop.overflow `hidden]
               (stack ~key:"i" ~width ~height ~corner_radius:8
                  [ thumbnail
                  ; with_props [Prop.pointer_enabled false]
                      (box ~key:"ring" ~width ~height ~corner_radius:8
                         ~border_width:2
                         ~border_color:"var(--ls-link-text-color, hsl(var(--primary)))"
                         ~background:"transparent"
                         ~opacity:(reactive (fun active -> if active then 1. else 0.12) selected)
                         []) ])
           ; Ui_parts.int_prop P.FontWeight
               ~value:(reactive (fun active -> if active then 600 else 400) selected)
               (text ~key:"t" ~font_size:"0.75rem" ~width ~line_height:"1rem"
                  ~value:label ~text_alignment:`center [])
           ] ])

(* -- menus & overlays -------------------------------------------------- *)

let menu_item_style =
  Slot_style.merge
    (Slot_style.make
       ~hover_background:"var(--lx-gray-05, hsl(var(--muted)))" ~hover_foreground:"inherit"
       ~focus_within_background:"var(--lx-gray-05, hsl(var(--muted)))" ())
    (Slot_style.typography ~font_size:"0.875rem" ~line_height:"1.42857" ())

let destructive_menu_item_style =
  Slot_style.merge menu_item_style
    (Slot_style.make
       ~hover_background:Ui_theme.Semantic.danger_bg
       ~hover_foreground:Ui_theme.Semantic.danger_text
       ~focus_within_background:Ui_theme.Semantic.danger_bg ())

let property_menu_width = 260
let property_menu_padding = 6

let styled_menu_item make ?style ?key ?gap ?main ?cross ?grow ?padding ?padding_horizontal ?padding_vertical ?margin ?margin_horizontal ?margin_vertical ?margin_top ?margin_right ?margin_bottom ?margin_left ?background ?foreground ?border_color ?border_width ?corner_radius ?width ?height ?min_width ?max_width ?min_height ?max_height ?container_relative_frame ?container_relative_frame_inset ?accessibility_identifier ?accessibility_identifier_signal ?foreground_signal ?background_signal ?style_class ?data_attrs ?data_attrs_signal ?on_appear ?on_frame ?on_pointer_enter ?on_pointer_leave ?text ?text_signal ?icon ?icon_signal ?selection_placement ?variant ?size ?selected ?checked ?selected_signal ?checked_signal ?disabled ?disabled_signal ?on_press ?on_press_detail ?on_pointer_down ?on_pointer_up ?on_context_menu ?tooltip ?tooltip_signal ?shortcut_hint ?shortcut_hint_signal ?transition (children : t list) =
  let default value fallback = Option.value value ~default:fallback in
  let defaults = if variant = Some `destructive then destructive_menu_item_style else menu_item_style in
  let style = match style with None -> defaults | Some style -> Slot_style.merge defaults style in
  let default_fg =
    if variant = Some `destructive then Ui_theme.Semantic.danger_text else "inherit"
  in
  make ?style:(Some style)
    ?key ?gap ?main:(Some (default main `start)) ?cross
    ?grow ?padding ?padding_horizontal:(Some (default padding_horizontal 8)) ?padding_vertical:(Some (default padding_vertical 6))
    ?margin ?margin_horizontal ?margin_vertical ?margin_top
    ?margin_right ?margin_bottom ?margin_left ?background
    ?foreground:(Some (default foreground default_fg)) ?border_color ?border_width ?corner_radius:(Some (default corner_radius 4))
    ?width ?height ?min_width ?max_width
    ?min_height ?max_height ?container_relative_frame ?container_relative_frame_inset
    ?accessibility_identifier ?accessibility_identifier_signal ?foreground_signal ?background_signal
    ?style_class ?data_attrs ?data_attrs_signal ?on_appear
    ?on_frame ?on_pointer_enter ?on_pointer_leave ?text ?text_signal
    ?icon ?icon_signal ?selection_placement ?variant:(Some (default variant `ghost))
    ?size ?selected ?checked ?selected_signal
    ?checked_signal ?disabled ?disabled_signal ?on_press
    ?on_press_detail ?on_pointer_down ?on_pointer_up ?on_context_menu
    ?tooltip ?tooltip_signal ?shortcut_hint ?shortcut_hint_signal
    ?transition
    children

let menu_item = styled_menu_item Lui_elements.menu_item
let dropdown_menu_item = styled_menu_item Lui_elements.dropdown_menu_item

let popover_card_style =
  Slot_style.merge
    (Slot_style.make
       ~shadow:"0 4px 6px -1px rgb(0 0 0 / 0.1), 0 2px 4px -2px rgb(0 0 0 / 0.1)" ())
    (Slot_style.merge
       (Slot_style.typography ~font_size:"0.875rem" ~line_height:"1.25rem" ())
       (Slot_style.collision ~collision_padding:5. ()))

let menu_surface_style ?max_height () =
  Slot_style.merge popover_card_style
    (Slot_style.make
       ?max_height_viewport:(match max_height with None -> Some 1. | Some _ -> None)
       ~overflow:`auto ())

(* A submenu trigger row sits inside its parent surface's padding and
   border. Add that inset to the standard 4px inter-menu gap so the
   child's edge clears the parent surface rather than merely clearing
   the trigger row. All callers here use the standard 1px menu border. *)
let nested_menu_side_offset ~parent_padding =
  float_of_int (parent_padding + 1) +. 4.

let dropdown_menu ?style ?key ?gap ?grow ?padding ?padding_horizontal ?padding_vertical ?margin ?margin_horizontal ?margin_vertical ?margin_top ?margin_right ?margin_bottom ?margin_left ?background ?foreground ?border_color ?border_width ?corner_radius ?width ?height ?min_width ?max_width ?min_height ?max_height ?container_relative_frame ?container_relative_frame_inset ?accessibility_identifier ?accessibility_identifier_signal ?foreground_signal ?background_signal ?style_class ?data_attrs ?data_attrs_signal ?on_appear ?on_pointer_enter ?on_pointer_leave ?target ?target_signal ?on_dismiss ?transition children =
  let default value fallback = Option.value value ~default:fallback in
  let defaults = menu_surface_style ?max_height () in
  let style = match style with None -> defaults | Some style -> Slot_style.merge defaults style in
  Lui_elements.dropdown_menu ~style ?key ~gap:(default gap 0) ?grow
    ~padding:(default padding 4) ?padding_horizontal ?padding_vertical
    ?margin ?margin_horizontal ?margin_vertical ?margin_top ?margin_right ?margin_bottom ?margin_left
    ~background:(default background "hsl(var(--popover))") ~foreground:(default foreground "inherit")
    ~border_color:(default border_color "hsl(var(--border))") ~border_width:(default border_width 1)
    ~corner_radius:(default corner_radius 6) ?width ?height ~min_width:(default min_width 128)
    ?max_width ?min_height ?max_height ?container_relative_frame ?container_relative_frame_inset
    ?accessibility_identifier ?accessibility_identifier_signal ?foreground_signal ?background_signal
    ~style_class:("ui__dropdown-menu-content " ^ default style_class "")
    ?data_attrs ?data_attrs_signal ?on_appear ?on_pointer_enter ?on_pointer_leave
    ?target ?target_signal ?on_dismiss ?transition children

(* The lui-overlay .ui__dropdown-menu-content/.ui__select-content card
   spec as props — migrated dropdown/select popups carry this chrome so
   the compat class can be dropped. [cls] keeps app-semantic hooks. *)
let menu_surface ?max_height element =
  with_props
    [ Prop.collision_padding 5.
    ; Prop.gap 0
    ; ( Prop.shadow "0 4px 6px -1px rgb(0 0 0 / 0.1), 0 2px 4px -2px rgb(0 0 0 / \
           0.1)" )
    ; Prop.font_size "0.875rem"
    ; Prop.line_height "1.25rem"
    ; (match max_height with
       | Some height -> Prop.max_height height
       | None -> Prop.max_height_viewport 1.)
    ; Prop.padding 4
    ; Prop.background "hsl(var(--popover))"
    ; Prop.foreground "inherit"
    ; Prop.border_color "hsl(var(--border))"
    ; Prop.border_width 1
    ; Prop.corner_radius 6
    ; Prop.overflow `auto ]
    element

let dropdown_menu_card ~key ?(cls = "") ~anchor ~anchor_alignment ?(offset = 0.) ~on_dismiss
    ?width ?max_height ?(data_attrs = []) items =
  dropdown_menu ~key ~target:(Menu_anchor {side=anchor; align=anchor_alignment; offset}) ~on_dismiss
    ~min_width:128 ?width ?max_height
    ~gap:0 ~padding:4
    ~background:"hsl(var(--popover))" ~foreground:"inherit"
    ~border_color:"hsl(var(--border))" ~border_width:1 ~corner_radius:6
    ~style_class:cls ~data_attrs items

let submenu ?key ?text ?icon ?label ?disabled ?disabled_signal ?on_dismiss items =
  menu_trigger ?key ?text ?icon ?label ?disabled ?disabled_signal
    (dropdown_menu ~target:(Menu_anchor {side=`right; align=`start; offset=4.}) ?on_dismiss items)

let menu_card ~key ?cls ~anchor ~anchor_alignment ?offset ~on_dismiss
    ?max_height ?data_attrs items : t =
  dropdown_menu_view (dropdown_menu_card ~key ?cls ~anchor ~anchor_alignment ?offset
    ~on_dismiss ?max_height ?data_attrs items)

(* Same chrome on a popover surface — for anchored popups whose children
   are not menu rows (dropdown_menu rejects non-menu children). *)
let popover_card ~key ?(cls = "") ~anchor ~anchor_alignment ?(offset = 0.) ~on_dismiss
    children : t =
  popover ~style:popover_card_style ~transition:popover_transition ~key
    ~target:(Anchor { side=anchor; source=Parent; align=anchor_alignment; offset; align_offset=0. }) ~on_dismiss
    ~min_width:128 ~padding:4
    ~background:"hsl(var(--popover))"
    ~border_color:"hsl(var(--border))" ~border_width:1
    ~corner_radius:6 ~style_class:cls children

(* Card shadows as with_props binds for ~at-anchored popups (point-
   anchored surfaces can't use the ~anchor recipes above): [card_shadow]
   is the .ui__popover-content/.ui__dropdown-menu-content shadow,
   [sub_card_shadow] the deeper .ui__dropdown-menu-sub-content variant. *)
let card_shadow =
  ( Prop.shadow "0 4px 6px -1px rgb(0 0 0 / 0.1), 0 2px 4px -2px rgb(0 0 0 / 0.1)"
  )

let sub_card_shadow =
  ( Prop.shadow "0 10px 15px -3px rgb(0 0 0 / 0.1), 0 4px 6px -4px rgb(0 0 0 / \
        0.1)" )

(* Keep the icon center 24px from each edge with a padded 32px target. *)
let dialog_close ~key ~label ~on_press : t =
  with_props
    [ Prop.position `absolute
    ; Prop.inset_top 8.
    ; Prop.inset_right 8.
    ; Prop.opacity 0.7
    ; Prop.hover_opacity 1. ]
    (button ~key ~variant:`ghost ~width:32 ~height:32 ~padding:8 ~corner_radius:4
       ~text:"" ~label ~main:`center ~cross:`center ~on_press
       [with_props [Prop.pointer_enabled false]
          (icon ~name:(`app "x") ~point_size:16 [])])

(* -- editor chrome (task 5) -------------------------------------------- *)

(* Floating action-bar capsule — the deleted
   .selection-action-bar/.table-action-bar card spec (popover bg, 6px
   radius, drop shadow) as props. Wraps an
   [Lui_element_combine.action_toolbar], optionally with leading content
   (e.g. the selected-count text). The kit composite's own
   `surface`/`corner_radius:20` are transparent on web, so the capsule
   is what paints the floating surface there. *)
let action_bar_capsule ~key ?(cls = "") ?border_color ?border_width
    child : t =
  with_props
    [ ( Prop.shadow "0 4px 16px rgba(0, 0, 0, 0.12), 0 1px 3px rgba(0, 0, 0, \
           0.08)" ) ]
    (box ~key ~style_class:cls ~background:"hsl(var(--popover))"
       ?border_color ?border_width ~corner_radius:6 [ child ])

(* Inline action toolbar with typed neutral chrome. Reveal opacity
   belongs to a wrapping row because Toolbar does not admit opacity;
   flex layout also avoids an inline toolbar's baseline gap on Web.
   Toolbar requires a non-empty accessibility label.
   Toolbar admits controls and control groups. Mount conditional controls
   with [if_toolbar] and group related inputs with ButtonGroup. *)
let flat_toolbar ~key ?(cls = "") ?opacity_signal ~label children : t =
  row ~style_class:cls ?opacity_signal ~min_width:0 ~cross:`center
    [ toolbar ~key ~orientation:`horizontal ~label ~gap:4
        ~background:"transparent" ~border_width:0 ~padding:0 ~corner_radius:0
        children ]

(* -- dialog chrome ------------------------------------------------------ *)

(* cljs AlertDialog chrome (shui dialog-confirm!) — shared by
   dialogs_view.confirm_view and the page_menu confirm layers. The card
   is hand-rolled (not the dialog kind) because outside presses must
   NOT dismiss; it rides a cover popover for the scrim + Escape.

   Both backends center the in-flow card through the cover column. *)
let alert_dialog_overlay ~key children =
  Lui_elements.custom (fun ctx parent ->
   !before_modal_mount ();
   Lui_elements.mount ctx ?parent (with_props
    [ Prop.position `fixed; Prop.inset 0.; Prop.z_index 999 ]
    (column ~key ~grow:1. ~main:`center ~cross:`center
       ~style_class:"ui__alert-dialog-overlay"
       ~background:
         "color-mix(in oklab, var(--lui-c-background) 80%, transparent)"
       children)))

let alert_dialog_content ~key ~data_attrs children : t =
 Lui_elements.scoped (fun ctx ->
  let viewport = Ui_services.viewport_width_signal
    ~scheduler:ctx.Lui_ui.ui_scheduler ~scope:ctx.Lui_ui.ui_scope in
  (Ui_parts.int_prop P.WidthValue
    ~value:(reactive (fun viewport ->
      int_of_float (Float.max 0. (Float.min 512. (viewport -. 32.)))) viewport)
    (with_props
    [ Prop.position `relative; Prop.z_index 999
    ; Prop.max_height_viewport 0.9; Prop.overflow `auto
    ; ( Prop.shadow "0 10px 15px -3px rgb(0 0 0 / 0.1), 0 4px 6px -4px \
            rgb(0 0 0 / 0.1)" ) ]
    (column ~key ~gap:16 ~padding:24 ~min_width:0 ~max_width:512 ~corner_radius:8
       ~border_width:1 ~border_color:"hsl(var(--border))"
       ~background:"var(--ls-primary-background-color, var(--lui-c-background))"
       ~style_class:"ui__alert-dialog-content"
       ~data_attrs children))))

(* gap-2 column (the deleted rule's text-align:left is the inherited
   default — no ancestor centers) *)
let alert_dialog_header ~key children =
  column ~key ~gap:8 ~style_class:"ui__alert-dialog-header" children

(* grid sibling of the header, not an AlertDialogDescription *)
let alert_dialog_main_content ~key children =
  box ~key ~padding_vertical:8
    ~style_class:"ui__alert-dialog-main-content" children

let alert_dialog_footer ~key children =
  row ~key ~main:`end_ ~gap:8 ~style_class:"ui__alert-dialog-footer"
    children


type calendar_value = {
  year : int;
  month : int;
  day : int;
  hours : int;
  minutes : int;
}

let calendar_year_in_bounds ?min_year ?max_year y =
  (match min_year with Some min_y -> y >= min_y | None -> true)
  && (match max_year with Some max_y -> y <= max_y | None -> true)

let parse_ascii_digits s start count =
  let len = String.length s in
  if start < 0 || start + count > len then None
  else
    let rec loop index acc =
      if index = start + count then Some acc
      else
        let c = s.[index] in
        if c >= '0' && c <= '9' then
          loop (index + 1) ((acc * 10) + (Char.code c - Char.code '0'))
        else None
    in
    loop start 0

(* Parse local ISO date/date-time inputs directly into wall-clock fields so
   DST spring-forward gaps are never shifted by host timezone normalization.
   Fall back to Dates.parse for zoned/natural inputs. *)
let parse_calendar_input raw =
  let s = String.trim raw in
  let len = String.length s in
  let date_shape = len >= 10 && s.[4] = '-' && s.[7] = '-' in
  let local_time_shape =
    (len = 16 || len = 19 || len = 23)
    && (s.[10] = 'T' || s.[10] = ' ')
    && s.[13] = ':'
    && (len = 16 || s.[16] = ':')
    && (len <> 23 || s.[19] = '.')
  in
  if date_shape && len = 10 then
    match parse_ascii_digits s 0 4, parse_ascii_digits s 5 2, parse_ascii_digits s 8 2 with
    | Some y, Some m, Some d
      when m >= 1 && m <= 12 && d >= 1 && d <= Dates.days_in_month ~y ~m ->
        Some (`Date (y, m, d))
    | _ -> None
  else if date_shape && local_time_shape then
    let sec = if len < 19 then Some 0 else parse_ascii_digits s 17 2 in
    let ms = if len = 23 then parse_ascii_digits s 20 3 else Some 0 in
    match
      parse_ascii_digits s 0 4, parse_ascii_digits s 5 2, parse_ascii_digits s 8 2,
      parse_ascii_digits s 11 2, parse_ascii_digits s 14 2, sec, ms
    with
    | Some y, Some m, Some d, Some hours, Some minutes, Some seconds, Some _ms
      when m >= 1 && m <= 12 && d >= 1 && d <= Dates.days_in_month ~y ~m
           && hours >= 0 && hours < 24 && minutes >= 0 && minutes < 60
           && seconds >= 0 && seconds < 60 ->
        Some (`Datetime (y, m, d, hours, minutes))
    | _ -> None
  else
    match Dates.parse s with
    | Some ms ->
        let f = Dates.fields ms in
        if String.contains s ':' then
          Some (`Datetime (f.year, f.month, f.day, f.hours, f.minutes))
        else
          Some (`Date (f.year, f.month, f.day))
    | None -> None

(* One day grid for editor calendars and standalone date selection. *)
let calendar_grid_bounded ?min_year ?max_year ~week_starts_on ~month_label ~day_label ~year ~month ~day ~tab_day ~on_navigate ~on_pick () : t =
  let today = Dates.today_journal_day () in
  let in_bounds y = calendar_year_in_bounds ?min_year ?max_year y in
  let cell ~outside y m d =
    let disabled = not (in_bounds y) in
    let focused = (not outside) && (not disabled) && day = Some d in
    let is_today = (y * 10000) + (m * 100) + d = today in
    let active_bg = "hsl(var(--primary))" in
    let active_fg = "hsl(var(--primary-foreground))" in
    with_props
      ([ Prop.font_size "0.875rem"; Prop.font_weight 400 ]
       @ if focused then
           [ Prop.hover_background active_bg; Prop.hover_foreground active_fg;
             Prop.focus_within_background active_bg;
             Prop.focus_shadow "0 0 0 2px hsl(var(--background)), 0 0 0 4px hsl(var(--ring))" ]
         else
           Prop.hover_background "var(--lx-gray-03, var(--ls-menu-hover-color, hsl(var(--muted))))"
           :: (if outside then [ Prop.opacity 0.55 ] else []))
      (button
         ~key:(Printf.sprintf "%04d-%02d-%02d" y m d)
         ~style_class:"ui__calendar-day" ~variant:`ghost
         ~accessibility_identifier:
           (Printf.sprintf "calendar-day-%04d-%02d-%02d" y m d)
         ~width:36 ~height:36 ~padding:0 ~corner_radius:6
         ~autofocus:focused
         ~disabled
         ~background:
           (if focused then active_bg
            else if is_today then "var(--lx-calendar-today-background)"
            else "transparent")
         ~foreground:
           (if outside then "var(--lx-gray-07, var(--ls-secondary-text-color))"
            else if focused then active_fg
            else if is_today then "var(--lx-calendar-today-foreground)"
            else "inherit")
         ~text:(string_of_int d)
         ~label:(day_label ~today:is_today ~year:y ~month:m ~day:d)
         ~data_attrs:
           ([ ("tabindex", if (not outside) && (not disabled) && d=tab_day then "0" else "-1") ]
           @ if focused then [ ("data-focused", "true") ] else [])
         ?on_navigate:(if disabled then None else Some (function
           | Key {key;shift} ->
               let ny,nm,nd = Dates.calendar_navigate ~week_starts_on ~year:y ~month:m ~day:d ~key ~shift in
               if in_bounds ny then on_navigate ny nm nd
           | _ -> ()))
         ~on_press:(fun _ -> if not disabled then on_pick y m d)
         [])
  in
  let days = Dates.days_in_month ~y:year ~m:month in
  let lead = Dates.weekday_offset ~week_starts_on
      (Dates.weekday ~year ~month ~day:1) in
  let py, pm = if month = 1 then (year - 1, 12) else (year, month - 1) in
  let ny, nm = if month = 12 then (year + 1, 1) else (year, month + 1) in
  let pdays = Dates.days_in_month ~y:py ~m:pm in
  column ~key:"grid" ~gap:4 ~width:276
    ~data_attrs:["role","grid";"aria-label",month_label ~year ~month;
                 "aria-multiselectable","false"]
    (List.init ((lead + days + 6) / 7) (fun week ->
       row ~key:("week-" ^ string_of_int week) ~gap:4
         ~data_attrs:["role","row"]
         (List.init 7 (fun weekday ->
            let d = week * 7 + weekday + 1 - lead in
            let outside,y,m,d =
              if d < 1 then true,py,pm,pdays+d
              else if d > days then true,ny,nm,d-days
              else false,year,month,d
            in
            box ~key:(Printf.sprintf "cell-%04d-%02d-%02d" y m d)
              ~width:36 ~height:36 ~data_attrs:["role","gridcell"]
              [cell ~outside y m d]))))

let calendar_grid ~week_starts_on ~month_label ~day_label ~year ~month ~day ~tab_day ~on_navigate ~on_pick : t =
  calendar_grid_bounded ~week_starts_on ~month_label ~day_label ~year ~month ~day ~tab_day ~on_navigate ~on_pick ()

let calendar_month_names translate =
  Array.map translate Dates.month_keys

let calendar_header ~clear ~previous ~next ~month ~year : t =
 Lui_elements.scoped (fun _ ->
  (stack ~key:"calendar-header" ~width:276 ~height:32 ~margin_top:4
    [ row ~key:"navigation" ~width:276 ~height:32 ~main:`end_ ~cross:`center ~gap:4
        ([previous;next] @ Option.to_list clear);
      row ~key:"caption" ~width:(if clear=None then 196 else 156) ~height:32 ~cross:`center ~gap:8
        [month;year] ]))

let calendar_nav_button_el ?disabled ?disabled_signal ~id ~label ~icon ~autofocus ~on_press () =
  with_props
    [ Prop.hover_background "var(--lx-gray-03, hsl(var(--muted)))" ]
    (icon_button ~variant:`ghost ~width:36 ~height:32 ~padding:0 ~border_width:1
       ~border_color:"var(--lx-popover-border, hsl(var(--border)))"
       ~corner_radius:6 ~accessibility_identifier:id ~label ~icon ~autofocus
       ?disabled ?disabled_signal ~on_press [])

let calendar_nav_button ~id ~label ~icon ~autofocus ~on_press =
  calendar_nav_button_el ~id ~label ~icon ~autofocus ~on_press ()

let calendar_core ?initial ?(datetime=false) ?(initial_focus_day=false)
    ~inline ~selection ?min_year ?max_year ?on_clear
    ?register_flush ~week_starts_on ~month_label ~day_label ~translate ~on_pick () : t =
 Lui_elements.scoped (fun context ->
  let in_bounds y = calendar_year_in_bounds ?min_year ?max_year y in
  let initial =
    match initial with
    | Some value -> value
    | None ->
        let now = Dates.fields (Dates.date_now ()) in
        { year = now.year; month = now.month; day = now.day;
          hours = now.hours; minutes = now.minutes }
  in
  let date =
    Signal.state context.Lui_ui.ui_scheduler
      (initial.year, initial.month, initial.day)
  in
  let month_open = Signal.state context.Lui_ui.ui_scheduler false in
  let day_focused = Signal.state context.Lui_ui.ui_scheduler initial_focus_day in
  let initial_time = Printf.sprintf "%02d:%02d" initial.hours initial.minutes in
  let time = Signal.state context.Lui_ui.ui_scheduler initial_time in
  let buffer = Signal.state context.Lui_ui.ui_scheduler "" in
  let committed = ref None in
  let clean_time = ref initial_time in
  let time_dirty = ref false in
  let selected_date = ref (initial.year, initial.month, initial.day) in
  let set_month y m =
    if in_bounds y && m >= 1 && m <= 12 then begin
      let _, _, d = Signal.get_state date in
      Signal.set day_focused false;
      Signal.set date (y, m, min d (Dates.days_in_month ~y ~m))
    end
  in
  let shift_month y m delta =
    let total = (y * 12) + (m - 1) + delta in
    let ny =
      if total >= 0 then total / 12
      else -(((-total) + 11) / 12)
    in
    let nm = total - (ny * 12) + 1 in
    ny, nm
  in
  let can_move delta (y, m, _) =
    let ny, _ = shift_month y m delta in
    in_bounds ny
  in
  let move delta =
    let y, m, _ = Signal.get_state date in
    let ny, nm = shift_month y m delta in
    if in_bounds ny then set_month ny nm
  in
  let time_fields () =
    let value = Signal.get_state time in
    let digit index = value.[index]>='0' && value.[index]<='9' in
    if String.length value=5 && value.[2]=':' && digit 0 && digit 1 && digit 3 && digit 4 then
      match int_of_string_opt (String.sub value 0 2), int_of_string_opt (String.sub value 3 2) with
      | Some hours,Some minutes when hours>=0 && hours<24 && minutes>=0 && minutes<60 -> Some (hours,minutes)
      | _ -> None
    else None
  in
  let commit ?instant ~select_date (value : calendar_value) =
    if in_bounds value.year && value.month >= 1 && value.month <= 12
       && value.day >= 1 && value.day <= Dates.days_in_month ~y:value.year ~m:value.month
       && value.hours >= 0 && value.hours < 24 && value.minutes >= 0 && value.minutes < 60
    then begin
      if select_date then begin
        selected_date := (value.year, value.month, value.day);
        Signal.set date (value.year, value.month, value.day);
        Signal.set day_focused true
      end;
      if datetime then begin
        let value_time = Printf.sprintf "%02d:%02d" value.hours value.minutes in
        Signal.set time value_time;
        clean_time := value_time;
        time_dirty := false
      end;
      let value = selection instant value in
      if !committed <> Some value then begin
        committed := Some value;
        on_pick value
      end
    end
  in
  let publish ~select_date year month day hours minutes =
    commit ~select_date { year; month; day; hours; minutes }
  in
  let pick ~select_date y m d =
    let selected = if datetime then time_fields () else Some (0,0) in
    Option.iter (fun (hours,minutes) -> publish ~select_date y m d hours minutes) selected
  in
  let commit_time () = let y,m,d = !selected_date in pick ~select_date:false y m d in
  (* Popovers can dismiss synchronously before the time input's blur submit
     is admitted. Owners flush the edit immediately before dismissal. *)
  Option.iter (fun register -> register (fun () ->
    if datetime && !time_dirty then commit_time ())) register_flush;
  let reset_selection () =
    time_dirty := false;
    committed := None;
    Signal.set day_focused false;
    if datetime then begin
      Signal.set time "00:00";
      clean_time := "00:00"
    end
  in
  let submit () =
    let input = String.trim (Signal.get_state buffer) in
    if datetime && not inline then
      Option.iter (fun instant ->
        let f = Dates.fields instant in
        commit ~instant ~select_date:true
          { year = f.year; month = f.month; day = f.day; hours = f.hours; minutes = f.minutes })
        (Dates.parse input)
    else match parse_calendar_input input with
    | Some (`Date (y, m, d)) when in_bounds y ->
        if datetime then
          pick ~select_date:true y m d
        else
          publish ~select_date:true y m d 0 0
    | Some (`Datetime (y, m, d, hours, minutes)) when in_bounds y ->
        if datetime then publish ~select_date:true y m d hours minutes
        else publish ~select_date:true y m d 0 0
    | Some _ | None -> ()
  in
  (with_props
     [ Prop.font_size "0.875rem"; Prop.line_height "1.25rem" ]
     (column ~accessibility_identifier:"date-time-picker" ~width:300 ~gap:8
        [
          column ~style_class:"ui__calendar" ~padding:12 ~gap:16
            [
              calendar_header
                ~clear:(Option.map (fun clear -> calendar_nav_button
                    ~id:"calendar-clear" ~autofocus:false ~label:(translate "ui/delete")
                    ~icon:(`app "trash") ~on_press:(fun _ ->
                      reset_selection ();
                      clear ())) on_clear)
                ~previous:(calendar_nav_button_el ~id:"calendar-prev" ~autofocus:(not inline && not initial_focus_day)
                    ~disabled:(reactive (fun d -> not (can_move (-1) d)) (Signal.value date))
                    ~label:(translate "editor.date-picker/previous-month")
                    ~icon:(`app "chevron-left") ~on_press:(fun _ -> move (-1)) ())
                ~next:(calendar_nav_button_el ~id:"calendar-next" ~autofocus:false
                    ~disabled:(reactive (fun d -> not (can_move 1 d)) (Signal.value date))
                    ~label:(translate "editor.date-picker/next-month")
                    ~icon:(`app "chevron-right") ~on_press:(fun _ -> move 1) ())
                ~month:(column ~min_width:0
                    [
                      button ~variant:`ghost
                        ~accessibility_identifier:"calendar-month" ~width:96
                        ~min_width:0 ~height:32 ~main:`start
                        ~text_alignment:`start ~padding_horizontal:12
                        ~padding_vertical:0 ~border_width:1
                        ~text:
                          (reactive
                             (fun (_, m, _) ->
                               (calendar_month_names translate).(m - 1))
                             (Signal.value date))
                        ~on_press:(fun _ ->
                          Signal.set month_open
                            (not (Signal.get_state month_open)))
                        [];
                      if_ ~test:(Signal.value month_open)
                        (menu_card ~key:"calendar-months" ~max_height:256
                           ~anchor:`below ~anchor_alignment:`start
                           ~on_dismiss:(fun _ -> Signal.set month_open false)
                           (Array.to_list
                              (Array.mapi
                                 (fun index name ->
                                   dropdown_menu_item ~text:name
                                        ~on_press:(fun _ ->
                                          let y, _, _ = Signal.get_state date in
                                          set_month y (index + 1);
                                          Signal.set month_open false)
                                        [])
                                 (calendar_month_names translate))));
                    ])
                ~year:(input ~accessibility_identifier:"calendar-year" ~width:52
                    ~height:32 ~padding_horizontal:8 ~padding_vertical:0
                    ~text:
                      (reactive
                         (fun (y, _, _) -> string_of_int y)
                         (Signal.value date))
                    ~on_input:(fun value ->
                          match int_of_string_opt value with
                          | Some y when y >= 1000 && y <= 9999 && in_bounds y ->
                              let _, m, _ = Signal.get_state date in
                              set_month y m
                          | _ -> ())
                    []);
              reactive
                (fun (year, month, d) focused ->
                  calendar_grid_bounded ?min_year ?max_year ~week_starts_on ~month_label ~day_label ~year ~month ~day:(if focused then Some d else None)
                    ~tab_day:d ~on_navigate:(fun y m d ->
                      if in_bounds y then begin
                        Signal.set date (y,m,d);
                        Signal.set day_focused true
                      end)
                    ~on_pick:(pick ~select_date:true) ())
                (Signal.value date) (Signal.value day_focused);
            ];
          column ~padding_horizontal:12 ~gap:20
            ((if datetime then
              [row ~key:"calendar-time" ~cross:`center ~gap:8
                [with_props [Prop.width_auto]
                 (input ~kind:`time ~accessibility_identifier:"calendar-time-input"
                   ~label:(translate "ui.calendar/time-label") ~height:32
                   ~padding_horizontal:12 ~padding_vertical:0 ~submit_on_blur:true
                   ~text:(reactive Fun.id (Signal.value time))
                   ~on_input:(fun value ->
                     Signal.set time value;
                     time_dirty := value <> !clean_time)
                   ~on_submit:(fun _ -> commit_time ()) []);
                 button ~variant:`ghost ~size:`sm ~height:28
                   ~padding_horizontal:12 ~padding_vertical:4
                   ~foreground:"hsl(var(--muted-foreground))"
                   ~text:(translate "ui/use-current-time")
                   ~accessibility_identifier:"calendar-current-time"
                   ~on_press:(fun _ ->
                     let now=Dates.fields (Dates.date_now ()) in
                     let y,m,d = !selected_date in
                     publish ~select_date:false y m d now.hours now.minutes) []]] else []) @ [
              input ~accessibility_identifier:"calendar-date-input" ~height:40
                ~margin_bottom:12
                ~placeholder:(translate "ui/date-natural-language-placeholder")
                ~on_input:(fun value -> Signal.set buffer value)
                ~on_submit:(fun _ -> submit ())
                [];
            ]);
        ])))

let civil_calendar ?initial ?(datetime=false) ?(initial_focus_day=false)
    ?min_year ?max_year ?on_clear ?register_flush ~week_starts_on ~month_label
    ~day_label ~translate ~on_pick () : t =
  calendar_core ?initial ~datetime ~initial_focus_day
    ~inline:true ~selection:(fun _ value -> value) ?min_year ?max_year ?on_clear
    ?register_flush ~week_starts_on ~month_label ~day_label ~translate
    ~on_pick ()

let calendar ?initial ?(datetime=false) ?(initial_focus_day=false) ?on_clear
    ?register_flush ~week_starts_on ~month_label ~day_label ~translate ~on_pick () : t =
  let initial =
    Option.map
      (fun ms ->
        let f = Dates.fields ms in
        { year = f.year; month = f.month; day = f.day;
          hours = f.hours; minutes = f.minutes })
      initial
  in
  calendar_core ?initial ~datetime ~initial_focus_day
    ~inline:false ?on_clear ?register_flush
    ~week_starts_on ~month_label ~day_label ~translate
    ~selection:(fun instant v ->
      match instant with
      | Some ms -> ms
      | None -> Dates.make ~year:v.year ~month:v.month ~day:v.day
                  ~hours:v.hours ~minutes:v.minutes ())
    ~on_pick ()

let date_picker ~week_starts_on ~month_label ~day_label ~translate ~on_pick = calendar ~week_starts_on ~month_label ~day_label ~translate ~on_pick ()
