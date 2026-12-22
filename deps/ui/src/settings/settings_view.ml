(* Settings theme/language helpers shared by the settings page, dialog and
   boot. Mirrors components/settings.cljs theme-modes-row + language-row,
   state/use-theme-mode! and theme.cljs DOM effects.
   Storage keys use cljs storage.cljs `(name key)` semantics. *)

open Lui_elements

module T = I18n
module C = Settings_controls

let languages =
  [ ("en", "English"); ("fr", {js|Français|js}); ("de", "Deutsch")
  ; ("nl", "Dutch (Nederlands)"); ("zh-CN", {js|简体中文|js})
  ; ("zh-Hant", {js|繁體中文|js}); ("af", "Afrikaans"); ("ca", {js|Català|js})
  ; ("es", {js|Español|js}); ("vi", {js|Tiếng Việt|js})
  ; ("nb-NO", {js|Norsk (bokmål)|js}); ("pl", "Polski")
  ; ("pt-BR", {js|Português (Brasileiro)|js}); ("pt-PT", {js|Português (Europeu)|js})
  ; ("ru", {js|Русский|js}); ("ja", {js|日本語|js}); ("it", "Italiano")
  ; ("tr", {js|Türkçe|js}); ("uk", {js|Українська|js}); ("ko", {js|한국어|js})
  ; ("sk", {js|Slovenčina|js}); ("fa", {js|فارسی|js}); ("id", "Bahasa Indonesia")
  ; ("cs", {js|Čeština|js}); ("ar", {js|العربية|js}) ]

(* cljs :ui/system-theme? default is (or util/mac? util/win32?) — the
   service resolves the raw preference including the host default *)
let current_mode () = Ui_services.theme_mode ()

(* theme.cljs container effect: dataset.theme + .dark class on
   documentElement, dark-theme vs white-theme light-theme on body *)
let last_theme_mode = ref ""

module Effective_theme = State_cell.Make (struct
  type t = string
  let name = "effective theme"
end)

let effective_mode requested =
  match Ui_theme.effective_mode (Ui_theme.mode_of_string requested) with
  | Ui_theme.Dark -> "dark"
  | Light -> "light"

let effective_theme_signal scheduler =
  let initial =
    match !last_theme_mode with
    | "" ->
        effective_mode (match current_mode () with
          | "system" -> if Ui_services.theme_prefers_dark () then "dark" else "light"
          | mode -> mode)
    | mode -> mode
  in
  Signal.value (Effective_theme.get_or_init scheduler initial)

(* cljs theme.cljs :theme-mode-changed — fires on effective-mode
   transitions (user toggle or system-follow), not on boot apply.
   Ordering is semantic: dataset -> plugin hook -> classes. *)
let apply_theme_dom requested =
  (* shared tokens land first — the snapshot is mode-stamped and the
     host installs it before the dataset/classes flip below. A static
     portable theme can force its declared appearance without rewriting
     the user's light/dark preference. *)
  let effective = effective_mode requested in
  Ui_theme.apply effective;
  Ui_services.theme_apply_dataset effective;
  if effective <> !last_theme_mode then (
    let first_apply = !last_theme_mode = "" in
    last_theme_mode := effective;
    Option.iter (fun state -> Signal.set state effective) !(Effective_theme.st);
    if not first_apply then Plugin_host.fire_theme_mode_changed effective);
  Ui_services.theme_apply_classes effective

(* state/use-theme-mode!: set dataset.theme + storage; system follows
   prefers-color-scheme *)
let use_mode mode =
  let effective =
    if mode = "system" then (
      Ui_services.theme_set_system_pref true;
      if Ui_services.theme_prefers_dark () then "dark" else "light")
    else (
      Ui_services.theme_set_system_pref false;
      mode)
  in
  (* cljs stores the *effective* mode in :ui/theme even under system *)
  apply_theme_dom effective;
  Ui_services.theme_set_pref effective

let current_lang () = Ui_services.doc_preferred_lang ()

let language_request = ref 0
let pending_language = ref None

let set_language ?(on_error = fun () -> ()) code =
  incr language_request;
  let request = !language_request in
  let previous = match !pending_language with
    | Some previous -> previous
    | None -> current_lang ()
  in
  pending_language := Some previous;
  let failed () =
    if request = !language_request then begin
      pending_language := None;
      Ui_services.doc_set_lang_pref previous;
      Ui_services.doc_set_lang previous;
      on_error ();
      Toast.error (T.t "ui/save-changes-error")
    end
  in
  Ui_services.doc_set_lang_pref code;
  Ui_services.doc_set_lang code;
  match I18n.load code with
  | load ->
      ignore
        (load
         |> Js.Promise.then_ (fun () ->
                if request = !language_request then begin
                  pending_language := None;
                  Ui_services.doc_reload ()
                end;
                Js.Promise.resolve ())
         |> Js.Promise.catch (fun _ -> failed (); Js.Promise.resolve ()))
  | exception _ -> failed ()

let lang_label_for code =
  match List.find_opt (fun (k, _) -> k = code) languages with
  | Some (_, l) -> l
  | None -> code

(* language dropdown — LUI select + anchored dropdown_menu (mounted =
   presented on every host; on_dismiss covers outside-tap and Escape) *)
let lang_menu_close mst =
  Signal.set mst false;
  Runtime.flush ()

let lang_menu ~scope ~key st mst =
  Ui_components.menu_card ~key:("lm-" ^ key)
    ~cls:"ls-select-content"
    ~anchor:`below ~anchor_alignment:`start
    ~on_dismiss:(fun _ev -> lang_menu_close mst)
    (List.mapi
       (fun i (code, label) ->
         (* Each language name is written in its own locale. *)
         let style = Settings_state.cjk_font_family ~lang:code "system"
           |> Option.map (fun font_family -> Slot_style.typography ~font_family ()) in
         Ui_components.dropdown_menu_item ?style
              ~key:(Printf.sprintf "lmi-%s-%d" key i)
              ~text:label ~selection_placement:`leading
              ~selected:(code = current_lang ())
              ~gap:8 ~padding_horizontal:8 ~padding_vertical:6
              ~corner_radius:4 ~min_height:32
              ~on_press:(fun _ev ->
                if code <> current_lang () then begin
                  Signal.set st label;
                  set_language ~on_error:(fun () ->
                      if Ui_effect.alive scope then begin
                        Runtime.signal_set st (lang_label_for (current_lang ()));
                        Runtime.flush ()
                      end) code
                end;
                lang_menu_close mst)
              [])
       languages)

let mode_label = function
  | "light" -> T.t "settings.general/theme-light"
  | "dark" -> T.t "settings.general/theme-dark"
  | "system" -> T.t "settings.general/theme-system"
  | mode -> invalid_arg mode

(* Keep the tab stop with the selected choice. Activating a different
   option by keyboard also moves focus, without replacing the controls. *)
let navigate_choice ?(columns = 1) ~prefix ~items ~index ~choose = function
  | Key { key; _ } ->
      let count = List.length items in
      let target =
        match key with
        | "ArrowRight" -> Some ((index + 1) mod count)
        | "ArrowLeft" -> Some ((index + count - 1) mod count)
        | "ArrowDown" -> Some ((index + columns) mod count)
        | "ArrowUp" -> Some ((index + count - columns) mod count)
        | "Home" -> Some 0
        | "End" -> Some (count - 1)
        | "Enter" | " " -> Some index
        | _ -> None
      in
      Option.iter (fun i ->
        let item = List.nth items i in
        choose item;
        Option.iter (fun el -> el.Ui_services.focus ())
          (Ui_services.dom_query ("#" ^ prefix ^ item))) target
  | Previous | Next -> ()

let scheme_sample (snapshot : Ui_theme.snapshot) width =
  let c = snapshot.colors in
  let stroke key width color =
    box ~key ~height:3 ~width ~corner_radius:2 ~background:color []
  in
  row ~key:(if snapshot.mode = Light then "light" else "dark")
    ~width ~height:63 ~cross:`center ~background:c.background
    [ box ~width:(width / 4) ~height:63 ~background:c.background_sunken []
    ; column ~padding_horizontal:6 ~gap:6
        [ stroke "title" (width / 3) c.foreground
        ; stroke "link" (width / 2) snapshot.editor.link
        ; stroke "text" (width / 4) c.foreground_muted ] ]

let theme_modes_ul ~st =
  let modes = ["light"; "dark"; "system"] in
  let choose mode =
    use_mode mode;
    Signal.set st mode;
    Runtime.flush ()
  in
  let item index mode =
    let thumbnail =
      match mode with
      | "system" ->
          row [ scheme_sample (Ui_theme.snapshot Light) 46
              ; scheme_sample (Ui_theme.snapshot Dark) 46 ]
      | _ -> scheme_sample (Ui_theme.snapshot (Ui_theme.mode_of_string mode)) 92
    in
    Ui_components.option_card ~key:("tm-" ^ mode) ~thumbnail ~label:(mode_label mode)
      ~identifier:("scheme-" ^ mode)
      ~on_navigate:(navigate_choice ~prefix:"scheme-" ~items:modes ~index ~choose)
      ~selected:(reactive (fun active -> active = mode) (Signal.value st))
      ~on_press:(fun _ -> choose mode) ()
  in
  row ~key:"tm" ~style_class:"cp__theme-modes-options" ~gap:12
    ~cross:`center ~min_height:85 ~min_width:0 ~flex_wrap:`wrap
    (List.mapi item modes)

let select_trigger ?key ?width ?(height = C.field_height) ?container_relative_frame
    ?text ?text_signal ?disabled_signal ~label ~opened () =
  let expanded = Signal.value opened in
  Ui_components.select_feedback ?disabled_signal @@
  Ui_components.with_props
    [Ui_components.Prop.font_size "0.875rem"; Ui_components.Prop.line_height "1.25rem"] @@
  Ui_parts.string_prop Lui_protocol.BorderColorValue
    ~value:(reactive (fun active -> if active then "hsl(var(--ring))" else "hsl(var(--border))") expanded)
    (select ?key ~label ?text ?text_signal ?disabled_signal ?container_relative_frame
       ?width ~height ~corner_radius:6 ~border_width:1
       ~background:(reactive (fun active ->
         if active then Ui_components.control_hover else "hsl(var(--background))") expanded)
       ~on_press:(fun _ -> Runtime.signal_set opened (not (Runtime.signal_get opened))) [])

(* shui select trigger + chevron; the popover mounts as a sibling so
   position:fixed anchors it under the trigger on both platforms *)
let lang_trigger ~(ctx : Lui_ui.ui_context) ~key ~(height : int) ~st =
  let mst = Signal.state ctx.Lui_ui.ui_scheduler false in
  Lui_elements.scoped (fun _ ->
    (* box (stack kind) so the host anchors the dropdown_menu to the
       select trigger — the cljs combobox markup maps onto select +
       anchored menu_item children *)
    (Lui_elements.box ~key:(key ^ "-w")
      ~style_class:"ls-select-wrap" ~width:C.field_width ~height
      ~max_width:320 ~corner_radius:6
      [ select_trigger ~key:(key ^ "-s") ~label:(T.t "settings.general/language")
          ~text_signal:(Signal.value st) ~container_relative_frame:`horizontal
          ~width:C.field_width ~height ~opened:mst ()
      ; reactive ~equal:( == ) (fun open_ ->
            if open_ then lang_menu ~scope:ctx.ui_scope ~key st mst
            else spacer ~key:(key ^ "-lm-x") [])
          (Signal.value mst)
      ]))


(* legacy simple body — kept for non-page callers; the settings dialog now
   renders the full settings panel via Settings_page.modal_body *)
let body (_ms : Model.t Signal.signal) : t =
 Lui_elements.scoped (fun ctx ->
  let mode = Signal.state ctx.ui_scheduler (current_mode ()) in
  let lang_label =
    Signal.state ctx.ui_scheduler (lang_label_for (current_lang ()))
  in
  let node =
    column ~key:"settings" ~style_class:"cp__settings" ~gap:16
      [ heading ~key:"st-h" ~level:`h2
          ~font_size:"1.125rem" ~font_weight:600 ~line_height:"1"
          ~data_attrs:[ ("style", "letter-spacing:-0.01em;margin:0") ]
          ~style_class:"ui__dialog-title" ~value:(T.t "nav/settings") []
      ; column ~key:"st-theme" ~style_class:"ls-settings-col" ~gap:8
          [ text ~key:"st-tl" ~value:(T.t "mobile.settings/theme") []
          ; theme_modes_ul ~st:mode
          ]
      ; column ~key:"st-lang" ~style_class:"ls-settings-col" ~gap:8
          [ text ~key:"st-ll" ~value:(T.t "settings.general/language") []
          ; lang_trigger ~ctx ~key:"st-ls" ~height:40
              ~st:lang_label
          ]
      ]
  in
  node)

(* cljs ui/toggle-theme — resolve system first, then flip light/dark *)
let toggle_theme () =
  let cur =
    match current_mode () with
    | "system" ->
        if Ui_services.theme_prefers_dark () then "dark" else "light"
    | m -> m
  in
  use_mode (if cur = "dark" then "light" else "dark")
