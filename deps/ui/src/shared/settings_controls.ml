(* Shared settings controls — the row/button/switch primitives the
   settings page, settings dialog, appearance popup and URL editor
   dialogs are built from. Component-kind mirrors of
   components/settings.cljs (ui/toggle, shui Switch/Checkbox,
   keyboard-shortcut, it rows); style_class keeps the cljs semantic
   classes for web parity. *)

open Lui_elements

let class_signal = Ui_parts.class_signal

let info_icon ~key ~title =
  box ~key ~opacity:0.56
    [ Ui_components.icon_button ~key:(key ^ "-button") ~variant:`ghost ~size:`icon
        ~style_class:"ls-info-icon" ~width:32 ~height:16 ~min_height:16
        ~padding_horizontal:8 ~padding_vertical:0 ~background:"transparent"
        ~icon:(`app "info-circle-filled") ~label:title ~tooltip:title [] ]

(* cljs print-shortcut-key (macOS): single letters uppercase, named keys
   map to their glyphs *)
let print_key k =
  match String.lowercase_ascii k with
  | "cmd" | "command" | "mod" -> {js|⌘|js}
  | "meta" -> {js|⌘|js}
  | "return" | "enter" -> {js|⏎|js}
  | "shift" -> {js|⇧|js}
  | "alt" | "option" | "opt" -> {js|⌥|js}
  | "ctrl" | "control" -> "Ctrl"
  | "space" -> "Space"
  | "up" -> {js|↑|js}
  | "down" -> {js|↓|js}
  | "left" -> {js|←|js}
  | "right" -> {js|→|js}
  | "tab" -> "Tab"
  | "delete" -> {js|⌫|js}
  | "backspace" -> {js|⌫|js}
  | s when String.length s = 1 -> String.uppercase_ascii s
  | s -> s

(* ui/render-keyboard-shortcut -> boxed+glowing separate keycaps — the
   shared keycap recipes carry the chrome the .keyboard-shortcut/
   .shui-shortcut-wrap CSS used to paint *)
let kbd_seq ~key ~binding:_ keys =
  Ui_components.shortcut_separate ~key ~glow:true
    (List.mapi
       (fun i k ->
         Ui_components.keycap ~key:(key ^ "-" ^ string_of_int i)
           ~boxed:true ~glow:true ~min_slot:20
           ~value:((print_key k)))
       keys)

(* ---- buttons ---- *)

let btn_base = "ui__button"

let variant_cls = function
  | `Solid -> "as-solid"
  | `Secondary -> "as-secondary"
  | `Outline -> "as-outline"
  | `Text -> "as-text"

let size_cls = function
  | `Default -> ""
  | `Sm -> "ls-btn-sm"

(* ui__button + variant + size, caller appends extra classes *)
let btn_cls ?(variant = `Solid) ?(size = `Default) () =
  match size with
  | `Default -> btn_base ^ " " ^ variant_cls variant
  | `Sm -> btn_base ^ " " ^ variant_cls variant ^ " " ^ size_cls `Sm

(* the same variants/sizes as typed props for native hosts *)
let btn_variant = function
  | `Solid -> `primary
  | `Secondary -> `secondary
  | `Outline -> `outline
  | `Text -> `ghost

let btn_size = function
  | `Default -> `default
  | `Sm -> `sm

(* ---- form controls ---- *)

(* ui/toggle -> shui Switch size sm. The cljs hidden input mirroring the
   switch state is gone: the switch kind embeds a real checkbox input on
   web, so no mirror is needed. Callers get the typed checked state. *)
let switch_el ~key ~on ~on_checked =
  switch_ ~key ~style_class:"ui__switch" ~width:32 ~height:18
    ~padding:3 ~border_width:0 ~corner_radius:9
    ~background:(if on then "hsl(var(--primary))" else "hsl(var(--input))")
    ~foreground:"hsl(var(--background))" ~checked:on
    ~on_toggle:on_checked
    []

let switch_el_signal ~key ~on_signal ~on_checked =
  switch_ ~key ~style_class:"ui__switch" ~width:32 ~height:18
    ~padding:3 ~border_width:0 ~corner_radius:9
    ~background_signal:
      (Signal.map
         (fun on -> if on then "hsl(var(--primary))" else "hsl(var(--input))")
         on_signal)
    ~foreground:"hsl(var(--background))" ~checked_signal:on_signal
    ~on_toggle:on_checked
    []

(* switch (+ optional detail children) — the switch-wrap cell contents
   of every toggle row *)
let switch_controls ~key ~on ~on_checked ?(extra = []) () =
  switch_el ~key:(key ^ "-sw") ~on ~on_checked :: extra

(* ---- rows ---- *)

(* cljs `toggle` row: label | switch (+detail); info icons are extra
   label children in cljs. ~binding_hint adds the show-brackets/wide-mode
   shortcut column (narrow switch wrap + right-aligned hint cell); the
   caller renders the hint so it can resolve the effective keymap
   binding reactively. *)
(* Toggle rows with a detail block (description or action button) place
   the detail beneath the switch, top-aligned with the label.  Keeping
   the tall detail cell beside the switch centered the label on the
   whole block and detached the description from its row. *)
let toggle_row ~key ~label ?(label_extra = []) ?(detail = [])
    ?(density = `regular) ?binding_hint ~on ~on_checked () =
  let has_hint = Option.is_some binding_hint in
  let switch = switch_el ~key:(key ^ "-sw") ~on ~on_checked in
  let control, cross =
    if detail <> [] && not has_hint then
      ( column ~key:(key ^ "-i") ~gap:8 ~min_width:0 ~cross:`start ~min_height:28
          [ row ~key:(key ^ "-sw-row") ~gap:16 ~cross:`center ~min_height:28
              [ switch ]
          ; column ~key:(key ^ "-detail") ~cross:`stretch ~min_width:0 detail ]
      , `start )
    else
      ( row ~key:(key ^ "-i") ~gap:16 ~cross:`center ~min_height:24
          ~min_width:0
          ?max_width:(if has_hint then Some 320 else None)
          [ switch ]
      , `center )
  in
  let side =
    match binding_hint with
    | Some hint ->
        [ row ~key:(key ^ "-k") ~grow:1. ~min_width:0 ~main:`end_ ~cross:`center
            [ hint ]
        ]
    | None -> []
  in
  Ui_components.form_row ~key ~density ~cross
    ~label:(Ui_components.form_label ~key:(key ^ "-l") ~density ~text:label ())
    ~label_extra ~control ~side ()

let toggle_row_signal ~key ~label ?(label_extra = []) ?(detail = [])
    ?(density = `regular) ~on_signal ~on_checked () =
  let switch = switch_el_signal ~key:(key ^ "-sw") ~on_signal ~on_checked in
  let control, cross =
    if detail <> [] then
      ( column ~key:(key ^ "-i") ~gap:8 ~min_width:0 ~cross:`start ~min_height:28
          [ row ~key:(key ^ "-sw-row") ~gap:16 ~cross:`center ~min_height:28
              [ switch ]
          ; column ~key:(key ^ "-detail") ~cross:`stretch ~min_width:0 detail ]
      , `start )
    else
      ( row ~key:(key ^ "-i") ~gap:16 ~cross:`center ~min_height:24
          ~min_width:0 [ switch ]
      , `center )
  in
  Ui_components.form_row ~key ~density ~cross
    ~label:(Ui_components.form_label ~key:(key ^ "-l") ~density ~text:label ())
    ~label_extra ~control ~side:[] ()

(* cljs row-with-button-action *)
let action_row ~key ~label ?description ~actions ?(desc = [])
    ?(stretch = false) ?(density = `regular) ?col_gap ?label_lh
    ?min_height () =
  Ui_components.form_row ~key ~density ?col_gap ?min_height
    ~label:
      (Ui_components.form_label ~key:(key ^ "-l") ~density ?line_height:label_lh
         ~text:label ())
    ?desc:
      (Option.map
         (fun d -> Ui_components.form_desc ~key:(key ^ "-d") ~value:d)
         description)
    ~control:
      (row ~key:(key ^ "-rc") ~cross:`center ~gap:8 ~min_width:0
         ?grow:(if stretch then Some 1. else None)
         [ box ~key:(key ^ "-a")
             ?grow:(if stretch then Some 1. else None)
             actions
         (* cljs renders the desc cell unconditionally *)
         ; Ui_components.with_props
             [ Ui_components.Prop.font_size "0.875rem" ]
             (row ~key:(key ^ "-desc") ~cross:`center desc)
         ])
    ()

(* Label/value rows keep their controls at their natural width. *)
let it_row ~key ~label ?(density = `regular) ?min_height ?(cross = `start) children =
  Ui_components.form_row ~key ~density ?min_height ~cross
    ~label:(Ui_components.form_label ~key:(key ^ "-l") ~density ~text:label ())
    ~control:
      (column ~key:(key ^ "-r") ~cross:`start
         children)
    ()

(* row: label | <a> outline button.  Secondary settings actions use the
   same neutral outline treatment as other row-level buttons. *)
let edit_link_row ~key ~label ~button ~href ?(min_height = 28) () =
  action_row ~key ~label ~min_height
    ~actions:
      [ row ~key:(key ^ "-link-wrap") ~cross:`center
          [ Ui_components.with_props
              [ Ui_components.Prop.font_size "0.875rem"
              ; Ui_components.Prop.font_weight 500
              ; Ui_components.Prop.line_height "1.25rem" ]
              (link ~key:(key ^ "-a")
                 ~style_class:( btn_cls ~variant:`Outline ~size:`Sm ())
                 ~url:href ~target:`self_ ~text:button
                 ~background:"transparent"
                 ~foreground:"hsl(var(--foreground))"
                 ~border_width:1
                 ~border_color:"var(--lx-gray-07, hsl(var(--border)))"
                 ~height:28 ~padding_horizontal:12 ~padding_vertical:4
                 ~corner_radius:4
                 ~data_attrs:[ "style", "text-decoration:none" ]
                 [])
          ]
      ]
    ()
