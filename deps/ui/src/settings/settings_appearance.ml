(* Shared by the settings window, settings dialog and quick appearance popup. *)
open Lui_elements

module T = I18n
module S = Settings_state
module V = Settings_view
module C = Settings_controls

let appearance_row ~id ~label ~detail ~control =
  row ~key:id ~accessibility_identifier:id ~gap:12 ~main:`space_between
    ~cross:`center ~flex_wrap:`wrap ~min_width:0
    [ column ~gap:3 ~min_width:0
        [ text ~value:label ~font_size:"0.875rem" ~font_weight:600 []
        ; detail ]
    ; control ]

let theme_row ~shortcut_hint ctx =
  let mode = Signal.state ctx.Lui_ui.ui_scheduler (V.current_mode ()) in
  appearance_row ~id:"settings-scheme" ~label:(T.t "settings.general/color-scheme")
    ~detail:(row ~gap:8 ~cross:`center
      [ text ~font_size:"0.75rem" ~foreground:Ui_components.control_secondary
          ~value:(reactive V.mode_label
            (V.effective_theme_signal ctx.ui_scheduler)) []
      ; shortcut_hint ~key:"theme-k" "ui/toggle-theme" ])
    ~control:(V.theme_modes_ul ~st:mode)

let font_button ~key ~label ~font_family ~active ~on_click =
  Ui_components.choice_feedback @@
  Ui_components.button ~text:"" ~key ~variant:`secondary ~selected:active
    ~accessibility_identifier:("editor-" ^ key) ~label
    ~height:40 ~padding_horizontal:16 ~padding_vertical:0
    ~border_width:(if active then 2 else 0)
    ~border_color:"hsl(var(--primary))"
    ~style_class:(C.btn_cls ~variant:`Secondary ())
    ~on_press:(fun _ -> on_click ())
    [ Ui_components.with_props [Ui_components.Prop.font_family font_family]
        (column ~key:(key ^ "-s") ~gap:0 ~cross:`stretch ~grow:1.
        [ text ~key:(key ^ "-ag")
            ~font_size:"0.875rem" ~font_weight:700 ~line_height:"1.25rem" ~height:20
            ~text_alignment:`center ~value:"Ag" []
        ; text ~key:(key ^ "-sm")
            ~font_size:"0.7rem" ~font_weight:500 ~line_height:"1rem" ~height:16
            ~text_alignment:`center ~value:label []
        ])
    ]

let editor_font_row ?(density = `regular) () =
  let font = S.current_editor_font () in
  let fb t label font_family =
    font_button ~key:("font-" ^ t) ~label ~font_family ~active:(font.S.ftype = t)
      ~on_click:(fun () -> S.set_editor_font_type t)
  in
  C.it_row ~key:"font" ~density ~label:(T.t "settings.general/editor-font")
    ~min_height:(if density=`compact then 72 else 80)
    [ row ~key:"font-btns" ~gap:8 ~min_width:0 ~flex_wrap:`wrap
        [ fb "default" (T.t "settings.general/font-default") "var(--ls-font-family, Inter)"
        ; fb "serif" (T.t "settings.general/font-serif") "Lyon-Text, Georgia, ui-serif, serif"
        ; fb "mono" (T.t "settings.general/font-mono") "iawriter-mono, Nitti, Menlo, Courier, monospace" ]
    ; Ui_components.with_props
        [ Ui_components.Prop.font_size "0.875rem"
        ; Ui_components.Prop.line_height "1.25rem"
        ; Ui_components.Prop.label_opacity 0.7
        ; Ui_components.Prop.cursor `pointer
        ; Ui_components.Prop.hover_background Ui_components.row_hover ]
        (Ui_components.checkbox ~key:"font-g" ~gap:4 ~margin_top:12
          ~min_height:(if density=`compact then 20 else 28)
          ~text:(T.t "settings.general/editor-font-set-global") ~label:(T.t "settings.general/editor-font-set-global")
          ~checked:font.S.fglobal
          ~on_toggle:(function
            | checked -> S.set_editor_font_global checked) [])
    ]

let color_names =
  [ "tomato"; "red"; "crimson"; "pink"; "plum"; "purple"; "violet"
  ; "indigo"; "blue"; "cyan"; "teal"; "green"; "grass"; "orange" ]

let color_label = function
  | "none" -> T.t "settings.general/accent-color-none-desc"
  | "logseq" -> T.t "settings.general/accent-color-logseq"
  | name -> T.t ("color/" ^ name)

let accents = "none" :: "logseq" :: color_names
let accent_columns = 8

let accent_swatch ~current ~choose index color =
  let none = color = "none" in
  let id = "accent-" ^ color in
  let label = color_label color in
  let selected name = name = color in
  let outline = "0 0 0 2px var(--ls-primary-text-color)" in
  Ui_components.choice_feedback @@
  Ui_components.with_props
    [ Ui_components.Prop.focus_shadow
        "0 0 0 1px hsl(var(--background)), 0 0 0 3px hsl(var(--ring))"
    ; Ui_components.Prop.selected_background "transparent"
    ; Ui_components.Prop.hover_background "var(--lx-gray-06)"
    ; Ui_components.Prop.pressed_opacity 1. ]
    (Ui_components.button ~text:"" ~key:id ~accessibility_identifier:id ~variant:`ghost
       ~label ~tooltip:label ~selected:(reactive selected current)
       ~data_attrs:(reactive (fun name ->
          ["tabindex", if selected name then "0" else "-1"]) current)
       ~width:28 ~height:28 ~padding:0 ~corner_radius:999 ~border_width:0
       ~main:`center ~cross:`center ~background:"transparent"
       ~on_navigate:(V.navigate_choice ~columns:accent_columns ~prefix:"accent-" ~items:accents ~index ~choose)
       ~on_press:(fun _ -> choose color)
       [ Ui_parts.string_prop Lui_protocol.Shadow
           ~value:(reactive (fun name -> if selected name then outline else "none") current)
           (row ~width:24 ~height:24 ~corner_radius:999 ~main:`center ~cross:`center
              [ row ~width:20 ~height:20 ~corner_radius:999 ~main:`center ~cross:`center
                  ~border_width:(if none then 1 else 0) ~border_color:Ui_components.control_secondary
                  ~background:(if none then "transparent" else "var(--rx-" ^ color ^ "-09)")
                  [ if none then
                      icon ~name:(Icons.name_ref "minus") ~point_size:14
                        ~foreground:"hsl(var(--destructive))" []
                    else
                      row ~opacity:(reactive (fun name -> if selected name then 1. else 0.) current)
                        [ icon ~name:(Icons.name_ref "check") ~point_size:15
                            ~foreground:(match color with
                              | "cyan" | "teal" | "green" | "grass" | "orange" -> "#121212"
                              | _ -> "#ffffff") [] ] ] ]) ])

let accent_row () =
  Lui_elements.scoped (fun ctx ->
    let accent = Signal.state ctx.ui_scheduler (S.current_accent ()) in
    let current = Signal.value accent in
    let choose color =
      S.set_accent color;
      Signal.set accent color;
      Runtime.flush ()
    in
    let label = T.t "settings.general/accent-color" in
    appearance_row ~id:"settings-accent" ~label
      ~detail:(text ~font_size:"0.75rem" ~foreground:Ui_components.control_secondary
         ~value:(reactive (function
           | "none" -> T.t "settings.general/accent-color-none"
           | name -> color_label name) current) [])
      ~control:(grid ~key:"acc-grid" ~columns:accent_columns ~gap:4 ~width:252
        ~data_attrs:["role","group"; "aria-label",label]
        (List.mapi (accent_swatch ~current ~choose) accents)))

let theme_thumbnail (snapshot : Ui_theme.snapshot) =
  let c = snapshot.colors in
  let chip color = box ~width:11 ~height:11 ~corner_radius:6 ~background:color [] in
  column ~width:112 ~height:68 ~padding:9 ~main:`space_between
    ~background:c.background ~border_width:1 ~border_color:c.border ~corner_radius:8
    [ row ~cross:`center ~gap:6
        [ text ~value:(T.t "settings.general/preview-type") ~font_size:"1.125rem" ~font_weight:600 ~foreground:c.foreground []
        ; text ~value:(T.t "settings.general/preview-link")
            ~font_size:"0.75rem" ~foreground:snapshot.editor.link [] ]
    ; row ~main:`space_between
        (List.map chip [c.foreground; c.danger; c.success; c.warning; snapshot.editor.link;
                        c.accent; c.foreground_muted]) ]

let portable_theme_row ~compact ctx themes =
  let active = List.find_opt (fun info -> info.Theme_host.active) themes in
  let effective = V.effective_theme_signal ctx.Lui_ui.ui_scheduler in
  let card ~key ~label ~selected ~disabled ~on_press preview =
    Ui_components.option_card ~key ~label ~width:112 ~height:68 ~disabled
      ~selected_signal:(Signal.constant ctx.ui_scheduler selected)
      ~on_press:(fun _ -> on_press (); S.poke ())
      ~thumbnail:(column [reactive (fun mode ->
          theme_thumbnail (preview (Ui_theme.mode_of_string mode))) effective]) ()
  in
  let default = card ~key:"theme-default" ~label:(T.t "settings.general/default-theme")
      ~selected:(Option.is_none active) ~disabled:false ~on_press:Theme_host.clear
      Ui_theme.base_snapshot in
  let package (info : Theme_host.info) =
    let disabled = info.disabled || Option.is_some info.error in
    let select () = ignore (Theme_host.activate info.id) in
    match info.preview with
    | Some compiled ->
        card ~key:info.id ~label:info.name ~selected:info.active ~disabled ~on_press:select
          (fun mode ->
            match Option.value compiled.forced_mode ~default:mode with
            | Light -> compiled.light_snapshot
            | Dark -> compiled.dark_snapshot)
    | None ->
        Ui_components.button ~key:info.id ~text:info.name ~variant:`secondary
          ~label:info.name ~selected:info.active ~disabled
          ~on_press:(fun _ -> select (); S.poke ()) []
  in
  let errors = List.filter_map (fun (info : Theme_host.info) ->
    Option.map (fun error -> text ~key:("error-" ^ info.id) ~font_size:"0.75rem"
      ~foreground:"hsl(var(--destructive))" ~value:(info.name ^ ": " ^ error) []) info.error)
    themes in
  column ~key:"themes" ~gap:8
    (appearance_row ~id:"settings-theme" ~label:(T.t "settings.general/theme")
      ~detail:(Ui_components.button ~key:"manage-themes" ~foreground:"var(--ls-link-text-color, hsl(var(--primary)))" ~variant:`ghost ~size:`sm
        ~padding:0 ~height:24 ~text:(T.t "settings.general/manage-themes")
        ~on_press:(fun _ ->
          if compact then Runtime.dismiss_appearance ();
          Plugin_host.pending_dialog_tab := Some "themes";
          Dialogs_state.open_ "plugins") [])
      ~control:(row ~gap:12 ~min_width:0 ~cross:`start ~flex_wrap:`wrap
        (default :: List.map package themes)) :: errors)

let note_preview () =
  column ~key:"note-preview" ~accessibility_identifier:"settings-preview" ~gap:5
    ~padding:12 ~corner_radius:8 ~background:"var(--ls-primary-background-color)"
    ~border_color:"var(--ls-border-color)" ~border_width:1
    [ text ~font_weight:600 ~font_size:"0.875rem"
        ~foreground:"var(--ls-primary-text-color)" ~value:(T.t "settings.general/preview") []
    ; row ~gap:6 ~cross:`center ~flex_wrap:`wrap
        [ box ~width:5 ~height:5 ~corner_radius:3 ~background:"var(--ls-block-bullet-color)" []
        ; text ~font_size:"0.875rem" ~foreground:"var(--ls-primary-text-color)"
            ~value:(T.t "settings.general/preview-note") []
        ; text ~font_size:"0.875rem" ~foreground:"var(--lx-link-text-color, var(--ls-link-text-color, hsl(var(--primary))))"
            ~value:(T.t "settings.general/preview-link") []
        ; text ~font_size:"0.75rem" ~foreground:Ui_components.tag_link_foreground
            ~value:(T.t "settings.general/preview-tag") [] ] ]

let group ~shortcut_hint ~compact ctx =
  let themes = Theme_host.list () in
  let line () = box ~height:1 ~background:"var(--ls-border-color)" [] in
  column ~key:"appearance" ~accessibility_identifier:"settings-appearance"
    ~min_width:0 ~gap:8
    [ row ~gap:8 ~cross:`center
        ([heading ~level:`h2 ~font_size:"0.9375rem" ~font_weight:600
            ~value:(T.t "settings.general/appearance") []]
         @ if compact then [] else [shortcut_hint ~key:"appearance-k" "ui/customize-appearance"])
    ; C.group ~key:"appearance-controls" ~gap:(if compact then 10 else 14) ~padding:14 ~dividers:false
        ([theme_row ~shortcut_hint ctx; line ()]
         @ (if compact && themes = [] then [] else [portable_theme_row ~compact ctx themes; line ()])
         @ [accent_row ()]
         @ (if themes = [] then [] else
              [text ~font_size:"0.75rem" ~foreground:Ui_components.control_secondary
                 ~value:(T.t "settings.general/accent-color-alert") []])
         @ [note_preview ()]) ]
