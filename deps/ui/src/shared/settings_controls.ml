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

let field_width = 200
let field_height = 30

let switch_el_signal ?label ~key ~on_signal ~on_checked () =
  Ui_components.with_props [Ui_components.Prop.cursor `pointer] @@
  switch_ ~key ?label ~style_class:"ui__switch" ~width:32 ~min_width:32 ~height:18
    ~padding:3 ~border_width:0 ~corner_radius:9
    ~background:(reactive (fun on -> if on then "hsl(var(--primary))" else "var(--lx-gray-07, hsl(var(--input)))") on_signal)
    ~foreground:"#ffffff" ~checked:(reactive Fun.id on_signal)
    ~on_toggle:on_checked []

let switch_el ~key ~on ~on_checked =
  Lui_elements.scoped (fun ctx ->
    switch_el_signal ~key ~on_signal:(Signal.constant ctx.ui_scheduler on) ~on_checked ())

let toggle_row_signal ~key ~label ?label_extra ?detail ?density ?binding_hint
    ~on_signal ~on_checked () =
  Ui_components.form_row ~key ?density ?label_extra ?detail ?binding_hint
    ~label:(Ui_components.form_label ~key:(key ^ "-l") ~text:label ())
    ~control:(switch_el_signal ~label ~key:(key ^ "-sw") ~on_signal ~on_checked ()) ()

let toggle_row ~key ~label ?label_extra ?detail ?density ?binding_hint ~on ~on_checked () =
  Lui_elements.scoped (fun ctx ->
    toggle_row_signal ~key ~label ?label_extra ?detail ?density ?binding_hint
      ~on_signal:(Signal.constant ctx.ui_scheduler on) ~on_checked ())

let action_row ~key ~label ~actions ?min_height () =
  Ui_components.form_row ~key ?min_height
    ~label:(Ui_components.form_label ~key:(key ^ "-l") ~text:label ())
    ~control:(row ~key:(key ^ "-a") ~cross:`center ~gap:8 ~min_width:0 actions) ()

let it_row ~key ~label ?density ?min_height children =
  Ui_components.form_row ~key ?density ?min_height
    ~label:(Ui_components.form_label ~key:(key ^ "-l") ~text:label ())
    ~control:(column ~key:(key ^ "-r") ~cross:`end_ ~min_width:0 children) ()

let group_background = "var(--lx-gray-03-alpha, var(--rx-gray-03-alpha))"

let group ~key ?style_class ?margin_bottom ?(padding = 12) ?(gap = 9) ?(dividers = true) children =
  column ~key ?style_class ?margin_bottom ~min_width:0 ~corner_radius:12 ~padding ~gap
    ~background:group_background
    (List.mapi (fun i child ->
       if i = 0 || not dividers then [child]
       else [box ~height:1 ~background:"var(--ls-border-color)" []; child]) children |> List.concat)
