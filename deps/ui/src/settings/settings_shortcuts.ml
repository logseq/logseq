(* The settings window and shortcut reference share one recorder and command list. *)
open Lui_elements

module T = I18n
module S = Settings_state

(* One binding chip. Chords keep a single data-shortcut-binding on the
   outer shui-shortcut-chord (cljs chord-sequence-keys); stroke groups
   are visual only so they are not read as alternative bindings. *)
let keymap_stroke_combo ~key stroke =
  Ui_components.shortcut_keycaps ~key:(key ^ "sc") ~style:`combo
    (Keymap_record.keycaps stroke)

let keymap_binding ~key (b : Keymap_data.binding) =
  let open Keymap_data in
  if b.kind = "chord" then
    box ~key ~style_class:"ls-dc" ~display:`contents
      [
        box ~key:(key ^ "w") ~style_class:"shui-shortcut-wrap"
          ~display:`inline_flex
          [
            Ui_components.shortcut_chord ~key:(key ^ "chord")
              ~data_binding:b.data
              (String.split_on_char ' ' b.data
              |> List.mapi (fun i stroke ->
                   (if i = 0 then []
                    else
                      [ Ui_components.chord_separator ~value:"->"
                          ~key:(key ^ "sep" ^ string_of_int i) () ])
                   @ [ keymap_stroke_combo ~key:(key ^ string_of_int i) stroke ])
              |> List.concat);
          ];
      ]
  else
    (* ls-dc is display:contents — the box is transparent on web, so the
     shortcut cells flow as direct children of the action wrap *)
    box ~key ~style_class:"ls-dc" ~display:`contents
      [
        box ~key:(key ^ "w") ~style_class:"shui-shortcut-wrap"
          ~display:`inline_flex
          [
            row ~key:(key ^ "d") ~cross:`center
              ~data_attrs:[ ("data-shortcut-binding", b.data) ]
              [
                Ui_components.shortcut_keycaps ~key:(key ^ "sc")
                  ~style:(if b.kind = "combo" then `combo else `separate) b.keys;

              ];
          ];
      ]

let binding_text (b : Keymap_data.binding) =
    String.split_on_char ' ' b.data
    |> List.map (fun stroke ->
        String.concat (if Ui_services.env_is_mac () then "" else "+") (Keymap_record.keycaps stroke))
    |> String.concat "  "

let reference_keycap ?key ?data_attrs value =
  text ?key ?data_attrs ~font_size:"0.8125rem" ~font_weight:400 ~line_height:"1.125rem"
    ~background:Ui_components.row_hover ~corner_radius:5 ~padding_horizontal:7 ~padding_vertical:3
    ~foreground:Ui_components.control_foreground ~value []

let reference_binding ~key (binding : Keymap_data.binding) =
  reference_keycap ~key ~data_attrs:["data-shortcut-binding", binding.data] (binding_text binding)

let shortcut_hint ?(render = keymap_binding) ~key id : t =
 scoped (fun ctx ->
  let revision = Signal.state ctx.ui_scheduler (Keymap_data.revision ()) in
  Keymap_data.on_shortcuts_changed ~scope:ctx.ui_scope (Runtime.signal_set revision);
  reactive
    (fun _ ->
      let mac = Ui_services.env_is_mac () in
      match Keymap_data.effective_shortcut id with
      | Keymap_data.Binds (_ :: _ as bindings) ->
          row ~key ~cross:`center ~gap:6 ~min_width:0 ~flex_wrap:`wrap
            (List.mapi
               (fun i binding ->
                 render ~key:(key ^ "-b" ^ string_of_int i)
                   (Keymap_data.binding_of_data ~mac binding))
               bindings)
      | Keymap_data.Unbound | Keymap_data.Disabled | Keymap_data.Binds [] ->
          Logseq_el.nothing)
    (Signal.value revision))

(* ---- keymap pane (components/shortcut.cljs page) ---- *)

type keymap_model = {
  km_query : string;
  km_filter : Keymap_data.filter;
  km_collapsed : string list;
  km_keys : string list;
  km_recording : bool;
  km_committed : bool;
  km_revision : int;
  km_list_rev : int;
}

let initial_keymap () =
  { km_query = ""; km_filter = Keymap_data.All; km_collapsed = [];
    km_keys = []; km_recording = false; km_committed = false;
    km_revision = Keymap_data.revision (); km_list_rev = 0 }

let keymap_label row = I18n.t ("command." ^ Keymap_data.command_id row.Keymap_data.title)


let keymap_pill st ~key ~title filter =
  let active s = s.km_filter = filter in
  let count model =
    string_of_int
      (Keymap_data.count ~query:model.km_query ~label:keymap_label filter)
  in
  reactive ~equal:(fun before after -> active before = active after)
    (fun model ->
      let checked = active model in
      Ui_components.with_props
        [ Ui_components.Prop.height_auto
        ; Ui_components.Prop.font_size "0.75rem"
        ; Ui_components.Prop.line_height "1rem"
        ; Ui_components.Prop.cursor `pointer
        ; Ui_components.Prop.hover_border "hsl(var(--foreground) / 0.32)"
        ; Ui_components.Prop.hover_foreground "inherit"
        ]
        (Ui_parts.string_prop Lui_protocol.AccessibilityLabel
           ~value:(reactive
             (fun model -> title ^ {js| · |js} ^ count model)
             (Signal.value st))
        (Ui_components.button ~key ~variant:`ghost ~text:""
           ~foreground:"inherit"
           ~selected:checked ~min_height:0 ~padding_vertical:2 ~padding_horizontal:8
           ~corner_radius:9999 ~border_width:1
           ~border_color:
             (if checked then "transparent"
              else "var(--lx-gray-06, var(--ls-border-color, hsl(var(--border))))")
           ~background:
             (if checked then
                "var(--lx-gray-06-alpha, var(--rx-gray-06-alpha))"
              else "transparent")
           ~on_press:(fun _ ->
             let model = Runtime.signal_get st in
             Runtime.signal_set st
               { model with
                 km_filter =
                   (if model.km_filter = filter then Keymap_data.All else filter) })
           [ row ~key:"label" ~cross:`center ~gap:3
               [ text ~key:"title" ~font_weight:(if checked then 500 else 400)
                   ~foreground:"inherit" ~value:title []
               ; Ui_components.with_props [ Ui_components.Prop.opacity 0.6 ]
                   (text ~key:"count" ~font_weight:400 ~foreground:"inherit"
                      ~value:(reactive (fun model -> {js|· |js} ^ count model)
                        (Signal.value st)) [])
               ] ])))
    (Signal.value st)

let keymap_recorded_keys ?(pending = false) ?(wrap = false) ?(trailing = [])
    strokes =
  row ~key:"recorded-keys" ~cross:`center ~main:`start ~gap:4 ~min_width:0
    ?grow:(if wrap then Some 1. else None)
    ~flex_wrap:(if wrap then `wrap else `nowrap)
    ~opacity:(if pending then 0.7 else 1.)
    ~data_attrs:[ ("data-recording-pending", string_of_bool pending) ]
    (List.mapi
       (fun i stroke ->
         keymap_binding
           ~key:("stroke-" ^ string_of_int i)
           {
             Keymap_data.kind =
               (if String.contains stroke '+' then "combo" else "separate");
             data = stroke;
             keys = Keymap_record.keycaps stroke;
           })
       strokes
    @ trailing)

let keymap_close_recorder st =
  Runtime.signal_set st
    { (Runtime.signal_get st) with km_recording = false; km_committed = true };
  match Ui_services.dom_query ".shortcut-keystroke-trigger" with
  | Some trigger -> trigger.Ui_services.focus ()
  | None -> ()

let keymap_focus_recorder () =
  match Ui_services.dom_query ".shortcut-filter-popover" with
  | Some popup -> popup.Ui_services.focus ()
  | None -> ()

(* Keyboard_capture is a singleton released only when the acquiring
   scope disposes, but LUI mounts a replacement branch before disposing
   the old one — a recorder/editor remounted by a rows rebuild would
   throw "already owned". Retry once the swap commits; the scope guard
   drops the retry if the view closed first. *)
let acquire_capture ?active_when ~scope record =
  let acquire () = Keyboard_capture.acquire ?active_when ~scope record in
  if Keyboard_capture.active () then
    ignore (Ui_effect.timeout ~scope 0 (fun () ->
      if not (Keyboard_capture.active ()) then acquire ()))
  else acquire ()

let keymap_recorder ~anchor st : t =
 Lui_elements.scoped (fun ctx ->
  let timer = ref None in
  let cancel () =
    Option.iter Ui_services.timers_clear_timeout !timer;
    timer := None
  in
  Signal.on_dispose ctx.Lui_ui.ui_scope cancel;
  let clear () =
    cancel ();
    Runtime.signal_set st
      { (Runtime.signal_get st) with km_keys = []; km_committed = false };
    keymap_focus_recorder ()
  in
  let record ev =
    let model = Runtime.signal_get st in
    match
      Keymap_record.update ~strokes:model.km_keys ~committed:model.km_committed
        ev
    with
    | Keymap_record.Ignore -> ()
    | Close ->
        cancel ();
        keymap_close_recorder st
    | Set (keys, committed) ->
        cancel ();
        Runtime.signal_set st
          { model with km_keys = keys; km_committed = committed };
        if keys <> [] && not committed then
          timer :=
            Some
              (Ui_services.timers_timeout
                 (fun () ->
                   timer := None;
                   if Ui_effect.alive ctx.ui_scope then
                     Runtime.signal_set st
                       { (Runtime.signal_get st) with km_committed = true })
                 400)
  in
  acquire_capture
    ~active_when:(fun ev ->
      match ev.Ui_services.target with
      | Some el -> el.Ui_services.closest ".shortcut-filter-popover" <> None
      | None -> false)
    ~scope:ctx.ui_scope record;
  (popover ~key:"key-recorder" ~style_class:"shortcut-filter-popover"
    ~target:(Anchor { side = `below; source = Target anchor;
      align = `end_; offset = 4.; align_offset = 0. }) ~width:288
    ~min_width:0 ~padding:0 ~corner_radius:8 ~border_width:1
    ~border_color:"hsl(var(--border))" ~background:"hsl(var(--background))"
    ~transition:Ui_components.popover_transition
    ~on_appear:(fun _ -> keymap_focus_recorder ())
    ~on_dismiss:(fun _ -> keymap_close_recorder st)
    [
      column ~gap:0 ~min_width:0
        [
          text ~font_size:"0.75rem" ~line_height:"16px" ~font_weight:500
            ~padding_horizontal:16 ~padding_vertical:8
            ~foreground:Ui_components.control_secondary
            ~on_press_detail:(fun _ -> keymap_focus_recorder ())
            ~value:(I18n.t "keymap/keystroke-filter")
            [];
          row ~cross:`center ~gap:8 ~min_height:40 ~padding_horizontal:16
            ~padding_vertical:8
            [
              reactive
                (fun model ->
                  if model.km_keys = [] then
                    text ~font_size:"0.875rem" ~min_height:24
                      ~foreground:Ui_components.control_secondary
                      ~value:(I18n.t "keymap/press-keys-to-filter")
                      []
                  else
                    keymap_recorded_keys ~wrap:true
                      ~pending:(not model.km_committed)
                      ~trailing:
                        [
                          Ui_components.icon_button ~key:"remove-key-filter" ~variant:`ghost
                            ~width:22 ~height:22 ~min_width:22 ~min_height:22
                            ~padding:0 ~icon:(`app "x")
                            ~label:(I18n.t "keymap/remove-filter")
                            ~on_press:(fun _ -> clear ())
                            [];
                        ]
                      model.km_keys)
                (Signal.value st);
            ];
          Ui_components.with_props
            [ Ui_components.Prop.margin 0; Ui_components.Prop.height 1 ]
            (separator []);
          row ~cross:`center ~main:`space_between ~gap:12 ~height:28
            ~padding_horizontal:16 ~padding_vertical:3
            [
              box ~grow:1.
                [
                  if_
                    ~test:
                      (reactive
                         (fun model -> model.km_keys <> [])
                         (Signal.value st))
                    (Ui_components.button ~text:"" ~variant:`ghost ~min_height:0 ~height:22 ~padding:0
                       ~label:(I18n.t "keymap/clear")
                       ~on_press:(fun _ -> clear ())
                       [
                         row ~cross:`center ~gap:4
                           [
                             Icons.icon ~size:12. "refresh";
                             text ~font_size:"0.75rem" ~line_height:"16px"
                               ~value:(I18n.t "keymap/clear") [];
                           ];
                       ]);
                ];
              if_
                ~test:
                  (reactive
                     (fun model -> model.km_keys <> [])
                     (Signal.value st))
                (row ~key:"remove-filter-hint" ~cross:`center ~gap:4
                   [
                     text ~font_size:"0.75rem" ~line_height:"16px"
                       ~foreground:Ui_components.control_secondary
                       ~value:(I18n.t "keymap/hint-remove")
                       [];
                     Ui_components.shortcut_keycaps ~key:"remove-key" ~style:`separate (Keymap_record.keycaps "backspace");
                   ]);
              text ~font_size:"0.75rem" ~line_height:"16px"
                ~foreground:Ui_components.control_secondary
                ~value:(I18n.t "keymap/hint-close")
                [];
              text ~key:"escape" ~font_size:"0.75rem" ~line_height:"16px"
                ~value:"Esc" [];
            ];
        ];
    ]))

let keymap_key_control ?editing ~anchor st =
  let open_ _ =
    let model = Runtime.signal_get st in
    if model.km_recording then keymap_close_recorder st
    else begin
      Option.iter (fun state -> Runtime.signal_set state None) editing;
      Runtime.signal_set st
        {
          model with
          km_query = "";
          km_recording = true;
          km_committed = model.km_keys <> [];
        }
    end
  in
  row ~key:"key-search" ~cross:`center ~gap:4
    [
      row ~key:"key-anchor" ~accessibility_identifier:anchor ~cross:`center ~gap:4
        [
          reactive
            (fun model ->
              Ui_components.button ~variant:`outline ~key:"key-trigger" ~tooltip:(T.t "keymap/search-by-keys")
                ~style_class:
                  ("shortcut-keystroke-trigger "
                  ^
                  if model.km_keys = [] then "shortcut-keystroke-inactive"
                  else "shortcut-keystroke-active")
                ~height:30 ~min_height:0
                ~min_width:(if model.km_keys = [] then 36 else 0)
                ~padding_vertical:0 ~padding_horizontal:10 ~corner_radius:6
                ~border_width:1
                ~border_color:"var(--lx-gray-07, hsl(var(--border)))"
                ~background:"var(--lx-gray-02, hsl(var(--muted)))"
                ~label:(T.t "keymap/search-by-keys") ~icon:(`app "keyboard")
                ~text:""
                ~on_press:open_
                (if model.km_keys = [] then []
                 else [ keymap_recorded_keys model.km_keys ]))
            (Signal.value st);
          if_
            ~test:
              (reactive (fun model -> model.km_keys <> []) (Signal.value st))
            (Ui_components.icon_button ~variant:`ghost ~width:20 ~height:20 ~min_width:0
               ~min_height:0 ~padding:4 ~icon:(`app "x")
               ~label:(I18n.t "keymap/clear-keystroke-filter")
               ~on_press:(fun _ ->
                 Runtime.signal_set st
                   {
                     (Runtime.signal_get st) with
                     km_keys = [];
                     km_committed = false;
                   })
               []);
        ];
      if_
        ~test:(reactive (fun model -> model.km_recording) (Signal.value st))
        (keymap_recorder ~anchor st);
    ]

let keymap_escape st =
  let current = Runtime.signal_get st in
  if String.trim current.km_query = "" then Ui_services.dom_focus_body ()
  else Runtime.signal_set st { current with km_query = "" }

let keymap_controls ?(sidebar = false) ?editing ~identifier ?on_appear ?search_identifier st =
  let categories =
    List.filter_map
      (function Keymap_data.Category title -> Some title | _ -> None)
      (Keymap_data.current_items ())
  in
  Ui_components.with_props
    [ Ui_components.Prop.position `sticky
    ; Ui_components.Prop.inset_top 0.
    ; Ui_components.Prop.z_index 10
    ; Ui_components.Prop.padding_top (if sidebar then 6 else 20)
    ; Ui_components.Prop.padding_bottom 5
    ]
  (column ~key:"km-ctl" ~style_class:"cp__shortcut-page-x-pane-controls" ~gap:8
    ~accessibility_identifier:identifier ?on_appear
    ~padding_horizontal:(if sidebar then 4 else 16)
    ~background:(if sidebar then Ui_components.sidebar_panel_background else "hsl(var(--background))")
    [
      row ~key:"km-tb" ~style_class:"shortcut-toolbar-row" ~cross:`center
        ~main:`space_between ~flex_wrap:`wrap ~gap:12
        [
          box ~key:"km-sw-w" ~grow:1. ~min_width:0
            [
              Ui_components.search_row ~key:"km-sw" ~height:30 ~radius:15
                ~font_size:"0.875rem" ~pad_left:28 ~pad_right:28 ~autofocus:(not sidebar)
                ~placeholder:(T.t "keymap/search-placeholder")
                ~text_signal:(reactive (fun s -> s.km_query) (Signal.value st))
                ~clear_label:(I18n.t "keymap/clear-search")
                ~on_clear:S.focus_keymap_search
                ?input_identifier:search_identifier
                ~input_data_attrs:[ "data-search-keys", "escape" ]
                ~on_text:(fun query ->
                  Runtime.signal_set st
                    {
                      (Runtime.signal_get st) with
                      km_query = query;
                      km_keys =
                        (if String.trim query <> "" then []
                         else (Runtime.signal_get st).km_keys);
                    })
                ();
            ];
          keymap_key_control ?editing ~anchor:(identifier ^ "-keys") st;
        ];
      row ~key:"km-pills" ~style_class:"shortcut-pills-row" ~cross:`center
        ~main:`space_between ~gap:8 ~flex_wrap:`wrap
        [
          toggle_group ~key:"km-fp" ~gap:4 ~style_class:"shortcut-filter-pills"
            ~border_width:0 ~background:"transparent"
            [
              keymap_pill st ~key:"km-pa" ~title:(T.t "keymap/all") Keymap_data.All;
              keymap_pill st ~key:"km-pc" ~title:(T.t "keymap/custom")
                Keymap_data.Custom;
              keymap_pill st ~key:"km-pu" ~title:(T.t "keymap/unset")
                Keymap_data.Unset;
              keymap_pill st ~key:"km-pd" ~title:(T.t "keymap/disabled")
                Keymap_data.Disabled;
            ];
          if_
            ~test:
              (reactive
                 (fun model -> String.trim model.km_query = "")
                 (Signal.value st))
            (row ~key:"km-sec" ~style_class:"ls-toolbar-gap" ~cross:`center
               ~height:26 ~gap:4
               [
                 Ui_components.icon_button ~variant:`ghost ~key:"km-fold" ~style_class:"icon-link" ~width:26
                   ~height:26 ~min_width:0 ~min_height:0 ~padding:4
                   ~tooltip:(T.t "keymap/toggle-categories-pane") ~label:(T.t "keymap/toggle-categories-pane") ~icon:(`app "fold")
                   ~on_press:(fun _ ->
                     let model = Runtime.signal_get st in
                     let collapsed =
                       if
                         List.for_all
                           (fun category ->
                             List.mem category model.km_collapsed)
                           categories
                       then []
                       else categories
                     in
                     Runtime.signal_set st
                       { model with km_collapsed = collapsed })
                   [];
                 Ui_components.icon_button ~variant:`ghost ~key:"km-rf" ~style_class:"icon-link" ~width:26
                   ~height:26 ~min_width:0 ~min_height:0 ~padding:4
                   ~tooltip:(T.t "keymap/refresh-all") ~label:(T.t "keymap/refresh-all") ~icon:(`app "refresh")
                   ~on_press:(fun _ ->
                     Keymap_data.reload_shortcuts ();
                     let model = Runtime.signal_get st in
                     Runtime.signal_set st
                       { model with
                         km_revision = Keymap_data.revision ();
                         km_list_rev = model.km_list_rev + 1 })
                   [];
               ]);
        ];
    ])

(* Category literals in keymap_data.ml map to shortcut.category/* keys *)
let keymap_category = function
  | "Global" -> "shortcut.category/global"
  | "Basics" -> "shortcut.category/basics"
  | "Navigation" -> "shortcut.category/navigating"
  | "Block editing general" -> "shortcut.category/block-editing"
  | "Block command editing" -> "shortcut.category/block-command-editing"
  | "Block selection (press Esc to quit selection)" ->
      "shortcut.category/block-selection"
  | "Formatting" -> "shortcut.category/formatting"
  | "Toggle" -> "shortcut.category/toggle"
  | "Plugins" -> "shortcut.category/plugins"
  | _ -> "shortcut.category/others"

let keymap_th ~key ~collapsed ~on_press label =
  Ui_components.row_feedback @@
  list_item ~key ~style_class:"th" ~on_press ~min_height:30
    ~padding_horizontal:10 ~corner_radius:6
    [ row ~grow:1. ~min_width:0 ~main:`space_between ~cross:`center ~gap:8
        [ text ~key:(key ^ "s") ~style_class:"ls-th-strong"
            ~font_size:"0.875rem" ~line_height:"1.25rem" ~font_weight:600
            ~grow:1. ~min_width:0 ~value:(T.t (keymap_category label)) []
        ; icon ~key:(key ^ "i") ~style_class:"ls-row" ~size:`sm ~foreground:Ui_components.control_secondary
            ~name:(if collapsed then `app "chevron-right" else `app "chevron-down") [] ] ]

let keymap_editor ~anchor st editing (r : Keymap_data.row) : t =
 Lui_elements.scoped (fun ctx ->
  let id = Keymap_data.command_id r.title in
  let global_capture = id = Keymap_data.quick_capture_id in
  let valid_shortcut value =
    if global_capture then Option.is_some (Keymap_data.quick_capture_hotkey value)
    else if Keymap_data.handler r = "auto-complete" then
      List.for_all Keymap_record.usable_while_typing (String.split_on_char ' ' value)
    else true in
  let draft = Signal.state ctx.Lui_ui.ui_scheduler ([], false) in
  let saved = Signal.state ctx.ui_scheduler (Keymap_data.revision (), None, "") in
  let timer = ref None in
  let cancel () =
    Option.iter Ui_services.timers_clear_timeout !timer;
    timer := None
  in
  Signal.on_dispose ctx.ui_scope cancel;
  let close () =
    cancel ();
    Runtime.signal_set editing None;
    Runtime.signal_set st { (Runtime.signal_get st) with
      km_revision = Keymap_data.revision () }
  in
  let current () =
    Keymap_data.row_with_shortcut ~mac:(Ui_services.env_is_mac ()) r
      (Keymap_data.effective_shortcut id)
  in
  let persist ?(undo=true) message f =
    cancel ();
    match f () with
    | snapshot ->
        let revision = Keymap_data.revision () in
        Runtime.signal_set st { (Runtime.signal_get st) with km_revision = revision };
        Runtime.signal_set draft ([], false);
        Runtime.signal_set saved
          (revision, (if undo then Some snapshot else None), message)
    | exception _ -> Toast.error (T.t "ui/save-changes-error")
  in
  let accept () =
    let keys, _ = Runtime.signal_get draft in
    let value = String.concat " " keys in
    if keys <> [] && valid_shortcut value && not (Keymap_data.already_bound id value) then
      let conflicts = Keymap_data.binding_conflicts id value in
      let message = if conflicts.exact = [] then
          T.t (if global_capture then "keymap/global-shortcut-saved" else "keymap/shortcut-added")
        else T.t1 "keymap/reassigned-from"
          (String.concat ", " (List.map keymap_label conflicts.exact)) in
      persist ~undo:(global_capture || conflicts.exact <> [] || conflicts.prefix <> [])
        message (fun () -> Keymap_data.reassign_binding id value)
  in
  let record ev =
    let strokes, evaluated = Runtime.signal_get draft in
    let conflicts = Keymap_data.binding_conflicts id (String.concat " " strokes) in
    let clear () = cancel (); Runtime.signal_set draft ([], false) in
    if ev.Ui_services.composing then ()
    else if ev.key = Some "Escape" then
      if strokes <> [] && not evaluated then clear () else close ()
    else if ev.key = Some "Enter" && (ev.meta || ev.ctrl)
        && evaluated && conflicts.exact <> [] then accept ()
    else if ev.key = Some "Backspace" && evaluated && strokes <> [] then clear ()
    else if ev.key = Some "Backspace" && strokes = [] then
      (match List.rev (Keymap_data.bindings id) with
       | [] -> ()
       | value :: _ -> persist (T.t "keymap/shortcut-removed")
           (fun () -> Keymap_data.remove_binding id value))
    else if evaluated && conflicts.exact <> [] then ()
    else match Keymap_record.key ev with
      | None -> ()
      | Some key ->
          let keys = if global_capture || evaluated then [key] else strokes @ [key] in
          if List.length keys <= 5 then begin
            cancel ();
            Runtime.signal_set draft (keys, false);
            timer := Some (Ui_services.timers_timeout (fun () ->
              timer := None;
              if Ui_effect.alive ctx.ui_scope then begin
                Runtime.signal_set draft (keys, true);
                if not (Keymap_data.already_bound id (String.concat " " keys))
                   && (Keymap_data.binding_conflicts id (String.concat " " keys)).exact = []
                then accept ()
              end) 400)
          end
  in
  acquire_capture ~scope:ctx.ui_scope record;
  Ui_components.with_props [Ui_components.Prop.position `fixed; Ui_components.Prop.collision_padding 12.] @@
  (popover ~key:"shortcut-customize" ~target:(Anchor { side = `below; source = Target anchor;
                                      align = `start; offset = 0.; align_offset = 0. })
    ~width:288 ~min_width:0 ~padding:12 ~corner_radius:8
    ~background:"hsl(var(--background))" ~border_width:1
    ~border_color:"hsl(var(--border))"
    ~on_dismiss:(fun _ -> close ())
    [ column ~gap:12 ~min_width:0
        [ text ~font_weight:600 ~value:(keymap_label r) []
        ; reactive (fun _ -> column ~gap:8 ~min_width:0
            (List.mapi (fun i (binding : Keymap_data.binding) ->
              row ~key:("binding-" ^ string_of_int i) ~gap:8 ~cross:`center
                ~min_width:0 ~flex_wrap:`wrap
                [ keymap_binding ~key:("bound-" ^ string_of_int i) binding
                ; Ui_components.icon_button ~variant:`ghost ~size:`icon
                    ~width:24 ~height:24 ~padding:4 ~icon:(`app "x") ~label:(T.t "keymap/remove-binding")
                    ~on_press:(fun _ -> persist (T.t "keymap/shortcut-removed") (fun () ->
                        Keymap_data.remove_binding id binding.data)) [] ])
              (current ()).bindings)) (Signal.value saved)
        ; text ~value:(T.t (if global_capture then "keymap/press-a-global-shortcut"
                            else "keymap/press-a-shortcut")) []
        ; reactive (fun (strokes, _) -> keymap_recorded_keys ~wrap:true strokes)
            (Signal.value draft)
        ; reactive (fun (strokes, _) ->
            let value = String.concat " " strokes in
            column ~gap:4 ~min_width:0
              (if strokes <> [] && not (valid_shortcut value) then
                 [text ~value:(T.t (if global_capture then "keymap/invalid-global-shortcut"
                                    else "keymap/invalid-autocomplete-shortcut")) []]
               else ((if Keymap_data.already_bound id value then
                  [text ~value:(T.t "keymap/already-bound") []]
                else []) @
               (let conflicts = Keymap_data.binding_conflicts id value in
                List.map (fun row ->
                  text ~value:(T.t1 "keymap/used-by-action" (keymap_label row)) []) conflicts.exact
                @ List.map (fun peer ->
                  row ~gap:4 ~flex_wrap:`wrap
                    [text ~value:(T.t "keymap/deactivates-chord") [];
                     text ~value:(keymap_label peer) []]) conflicts.prefix
                @ List.map (fun row ->
                  text ~value:(T.t1 "keymap/also-used-for-action" (keymap_label row)) []) conflicts.cross_context))))
            (Signal.value draft)
        ; reactive (fun (expected, snapshot, message) ->
            row ~gap:8 ~min_width:0 ~flex_wrap:`wrap
              ([text ~value:message []] @ match snapshot with
               | None -> []
               | Some snapshot ->
                   [Ui_components.button ~variant:`ghost ~size:`sm
                     ~text:(T.t "keymap/undo") ~on_press:(fun _ ->
                       cancel ();
                       match Keymap_data.undo_shortcuts ~expected snapshot with
                       | () ->
                           let revision = Keymap_data.revision () in
                           Runtime.signal_set st { (Runtime.signal_get st) with km_revision = revision };
                           Runtime.signal_set draft ([], false);
                           Runtime.signal_set saved (revision, None, "")
                       | exception _ -> Toast.error (T.t "ui/save-changes-error")) []]))
            (Signal.value saved)
        ; divider ~height:1 ~background:"hsl(var(--border))" []
        ; reactive (fun (keys, evaluated) _ ->
            let hint label keys = row ~gap:4 ~cross:`center
              [text ~font_size:"12px" ~foreground:Ui_components.control_secondary
                ~value:(T.t label) []; keymap_recorded_keys keys] in
            let conflict = (Keymap_data.binding_conflicts id (String.concat " " keys)).exact <> [] in
            row ~gap:8 ~min_width:0 ~main:`space_between ~cross:`center
              [ row ~gap:4
                  (if (keys = [] || evaluated) && Keymap_data.custom (current ()) then
                    [ Ui_components.button ~variant:`ghost ~size:`sm
                        ~text:(T.t "keymap/reset")
                        ~on_press:(fun _ ->
                          let revision = Keymap_data.revision () in
                          persist (T.t "keymap/reset-to-default")
                            (fun () -> Keymap_data.reset_binding id);
                          if Keymap_data.revision () <> revision then
                            timer := Some (Ui_services.timers_timeout (fun () ->
                              timer := None;
                              if Ui_effect.alive ctx.ui_scope then close ()) 300)) [] ]
                   else [])
              ; row ~gap:8 ~cross:`center
                  ((if evaluated && conflict then
                      [hint "keymap/hint-reassign"
                        [if Ui_services.env_is_mac () then "meta+enter" else "ctrl+enter"]]
                    else [])
                   @ (if (keys = [] || evaluated) && (Keymap_data.bindings id <> [] || conflict)
                      then [hint "keymap/hint-remove" ["backspace"]] else [])
                   @ [hint (if keys <> [] && not evaluated then "keymap/hint-cancel"
                       else "keymap/hint-close") ["escape"]]) ])
            (Signal.value draft) (Signal.value saved)
        ]
    ]))

let keymap_row st editing ~key ~anchor (r : Keymap_data.row) =
  let open Keymap_data in
  let id = command_id r.title in
  let editing_row selected = selected = Some (id, anchor) in
  Ui_components.row_feedback @@
  list_item ~key ~style_class:"shortcut-row"
    ~min_height:38 ~padding_vertical:6 ~padding_horizontal:10
    ~on_press:(fun _ -> Runtime.signal_set st
        { (Runtime.signal_get st) with km_recording = false };
        Runtime.signal_set editing (Some (id, anchor)))
    [ row ~key:(key ^ "r") ~cross:`center ~main:`space_between ~grow:1.
        ~min_width:0 ~gap:12 ~flex_wrap:`wrap
        [ box ~key:(key ^ "l") ~grow:1. ~min_width:0
            [ text ~key:(key ^ "lx") ~style_class:"ls-kbd-label"
                ~font_size:"14px" ~line_height:"1.25rem"
                ~value:(keymap_label r) []
            ]
        ; reactive
            ~equal:(fun before after -> before.km_revision = after.km_revision)
            (fun _ ->
              let current =
                row_with_shortcut ~mac:(Ui_services.env_is_mac ()) r
                  (effective_shortcut id)
              in
              let prompt value =
                text ~font_size:"0.8125rem" ~foreground:Ui_components.control_secondary ~value []
              in
              let bindings =
                if current.unset then [prompt (T.t "keymap/record-shortcut")]
                else if Keymap_data.disabled current then [prompt (T.t "keymap/disabled")]
                else List.mapi (fun i (binding : binding) ->
                  text ~key:(key ^ "b" ^ string_of_int i) ~font_size:"0.8125rem" ~font_weight:400
                    ~foreground:Ui_components.control_foreground ~letter_spacing:0.35
                    ~data_attrs:["data-shortcut-binding", binding.data] ~value:(binding_text binding) [])
                    current.bindings
              in
              Ui_parts.string_prop Lui_protocol.BorderColorValue
                ~value:(reactive (fun selected ->
                  if editing_row selected then "hsl(var(--primary))" else "transparent") (Signal.value editing))
              (row ~key:(key ^ "a") ~accessibility_identifier:anchor
                ~cross:`center ~main:`center ~gap:12 ~width:160
                ~min_height:26 ~padding_horizontal:6 ~flex_wrap:`wrap ~corner_radius:6
                ~border_width:1
                ~background:(if current.unset || Keymap_data.disabled current then "var(--lx-gray-04)"
                             else Ui_components.row_hover)
                (if Keymap_data.custom current then
                   box ~width:6 ~height:6 ~corner_radius:3 ~background:"hsl(var(--primary))"
                     ~style_class:"shortcut-status-label" [] :: bindings
                 else bindings)))
            (Signal.value st)
        ]
    ; (if id = Keymap_data.quick_capture_id then
         reactive (fun _ _ ->
           let desired = Keymap_data.effective_quick_capture_hotkey () in
           let failed = S.quick_capture_failed () in
           if Option.is_some failed && failed = desired then
             text ~font_size:"0.75rem" ~foreground:"var(--lx-red-11, hsl(var(--destructive)))"
               ~value:(T.t "keymap/global-shortcut-unavailable") []
           else Logseq_el.nothing) (S.signal ()) (Signal.value st)
       else Logseq_el.nothing)
    ; if_ ~test:(reactive editing_row (Signal.value editing))
        (keymap_editor ~anchor st editing r)
    ]

let keymap_pane ?state ?(placement = `Standalone) () : t =
 let sidebar = placement = `Sidebar in
 let embedded = sidebar || placement = `Settings in
 Lui_elements.scoped (fun context ->
  S.ensure context;
  let viewport = Ui_services.viewport_height_signal
      ~scheduler:context.Lui_ui.ui_scheduler ~scope:context.ui_scope in
  let width = Ui_services.viewport_width_signal
      ~scheduler:context.ui_scheduler ~scope:context.ui_scope in
  let header_height = Signal.state context.ui_scheduler 120. in
  let identifier = "keymap-controls-" ^ Ui_services.env_random_uuid () in
  let measure_header () =
    Ui_effect.task ~scope:context.ui_scope (Ui_services.dom_measure_rect identifier)
      ~ok:(fun (_, _, _, height) ->
        if height > 0. then Runtime.signal_set header_height height)
      ~error:(fun error -> Ui_services.log_error ("Shortcut header measurement failed", error)) in
  let subscription = Signal.subscribe ~emit_initial:false width (fun _ -> measure_header ()) in
  Signal.on_dispose context.ui_scope (fun () -> Signal.dispose_subscription subscription);
  Keymap_data.reload_shortcuts ();
  let st =
    match state with
    | Some state -> state
    | None -> Signal.state context.Lui_ui.ui_scheduler (initial_keymap ())
  in
  Keymap_data.on_shortcuts_changed ~scope:context.ui_scope
    (fun km_revision -> Signal.update st (fun current -> { current with km_revision }); Runtime.flush ());
  let editing = Signal.state context.Lui_ui.ui_scheduler None in
  let search_identifier = identifier ^ "-search" in
  Ui_services.dom_subscribe_field_key ~scope:context.ui_scope ~identifier:search_identifier
    (function "Escape" -> keymap_escape st; true | _ -> false);
  Signal.set st { (Runtime.signal_get st) with km_recording = false;
    km_revision = Keymap_data.revision () };
  let rows model editing_id =
    let items =
      Keymap_data.visible_items
        ~keep:(fun row -> Option.map fst editing_id = Some (Keymap_data.command_id row.title))
        ~keystroke:(String.concat " " model.km_keys)
        ~query:model.km_query ~filter:model.km_filter
        ~label:keymap_label
    in
    let grouped = List.exists (function Keymap_data.Category _ -> true | _ -> false) items in
    let group category rows =
      let collapsed = grouped && List.mem category model.km_collapsed in
      let toggle _ =
        let current = Runtime.signal_get st in
        let categories = current.km_collapsed in
        let km_collapsed = if List.mem category categories then List.filter ((<>) category) categories
          else category :: categories in
        Runtime.signal_set st {current with km_collapsed}
      in
      let header = if grouped && category <> "" then
          [keymap_th ~key:("km-category-" ^ category) ~collapsed ~on_press:toggle category]
        else [] in
      let body = if collapsed || rows = [] then [] else
        [Settings_controls.group ~key:("bindings-" ^ category) ~padding:0 ~gap:0
           (List.rev_map (fun (row : Keymap_data.row) ->
              keymap_row st editing ~key:("km-command-" ^ category ^ "-" ^ row.title)
                ~anchor:(identifier ^ "-" ^ Ui_services.uri_encode_component category ^ "-" ^ Keymap_data.command_id row.title) row) rows)] in
      let help = if not collapsed && List.exists (fun (row : Keymap_data.row) ->
          Keymap_data.command_id row.title = Keymap_data.quick_capture_id) rows then
          [Ui_components.form_desc ~key:"global-help" ~value:(T.t "keymap/global-help")]
        else [] in
      column ~key:("group-" ^ category) ~min_width:0 ~gap:5 (header @ body @ help)
    in
    let rec sections category rows acc = function
      | Keymap_data.Category next :: rest ->
          let acc = if category = "" then acc else group category rows :: acc in
          sections next [] acc rest
      | Keymap_data.Shortcut row :: rest -> sections category (row :: rows) acc rest
      | [] -> List.rev (group category rows :: acc)
    in
    if items = [] then
      Ui_components.with_props
        [Ui_components.Prop.foreground "var(--lx-gray-09, var(--rx-gray-09))"]
      (Ui_parts.int_prop Lui_protocol.MinHeight
        ~value:(reactive (fun height header ->
          max 0 (int_of_float ((height *. 0.6) -. header))) viewport (Signal.value header_height))
      (column ~key:"km-empty" ~cross:`center ~main:`center ~gap:8
        ~on_appear:(fun _ -> measure_header ())
        [
          Icons.icon ~size:24. "list-search";
          text ~value:(I18n.t "keymap/no-matching-shortcuts") [];
        ]))
    else
      Ui_components.with_props [Ui_components.Prop.overflow `visible]
        (column ~key:"km-ul" ~style_class:"ls-plain-list"
          ~gap:16 ~padding_horizontal:(if sidebar then 0 else 16) ~padding_vertical:8 (sections "" [] [] items))
  in
  let results_container children =
    Ui_components.with_props [Ui_components.Prop.padding_bottom 16]
      (if embedded then
         column ~key:"km-art" ~min_height:0 ~margin_top:4 children
       else
         scroll ~key:"km-art" ~orientation:`vertical ~grow:1. ~min_height:0
           ~margin_top:4 children) in
  (Ui_components.with_props
     [
       Ui_components.Prop.font_size "0.875rem";
       Ui_components.Prop.line_height "1.25rem";
     ]
     (column ~key:"pane-keymap" ~style_class:"cp__shortcut-page-x" ~grow:(if embedded then 0. else 1.)
        ~min_height:0
        [
          keymap_controls ~sidebar ~editing ~identifier ~search_identifier
            ~on_appear:(fun _ -> measure_header ()) st;
          Ui_components.with_props [Ui_components.Prop.padding_horizontal (if sidebar then 8 else 24); Ui_components.Prop.padding_top 4]
            (Ui_components.form_desc ~key:"shortcut-help" ~value:(T.t "keymap/filter-help"));
          results_container
            [
              reactive
                ~equal:(fun (previous, previous_editing) (current, current_editing) ->
                  previous_editing = current_editing
                  && previous.km_query = current.km_query
                  && previous.km_filter = current.km_filter
                  && previous.km_collapsed = current.km_collapsed
                  && previous.km_keys = current.km_keys
                  (* km_revision only refreshes each row's binding chips
                     through the per-row reactives; rebuilding the list on
                     every save would remount the open editor — and its
                     keyboard capture — mid-edit. km_list_rev bumps only
                     on explicit reloads so filter membership can still
                     refresh. *)
                  && previous.km_list_rev = current.km_list_rev)
                rows (Signal.value st) (Signal.value editing);
            ];
        ])))
