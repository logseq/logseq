(* Generic dialog host mounted in .cp__overlays. Renders the
   Dialogs_state stack: named dialogs, the text prompt and the e2ee
   ui-request modal are dialog kind modals (own scrim, focus trap,
   outside-press/Escape dismiss); the confirm layer stays a custom
   alertdialog (outside presses do NOT dismiss — Escape and the footer
   buttons are the only way out), inside a cover popover that owns
   native modal input. *)

open Lui_elements


let keyed = Lui_elements.keyed

let dialog_close ~key close =
  Ui_components.dialog_close ~key ~label:(I18n.t "ui/close")
    ~on_press:(fun _ -> close ())

let logs_body read repo =
  scoped (fun ctx ->
    let module Color = Ui_theme.Semantic in
    let load source = source, read source in
    let snapshot = Signal.state ctx.ui_scheduler (load `Native) in
    let current = Signal.value snapshot in
    let select source = Runtime.signal_set snapshot (load source) in
    let tab source label =
      let active (selected, _) = selected = source in
      toggle_button ~variant:`ghost ~height:28 ~padding_horizontal:10 ~corner_radius:6
        ~text:label ~checked:(reactive active current)
        ~background:(reactive (fun value ->
          if active value then Color.active_tab_bg else "transparent") current)
        ~foreground:Color.text_primary ~on_toggle:(fun _ -> select source) []
    in
    let viewport = Ui_services.viewport_height_signal
      ~scheduler:ctx.ui_scheduler ~scope:ctx.ui_scope in
    let content = function
      | _, Ok contents when contents <> "" ->
          list ~scroll_end_pin:true ~grow:1. ~min_height:0
            [ text ~padding:12 ~white_space:`pre_wrap ~font_size:"0.8125rem"
                ~font_family:"var(--ls-font-family-code, monospace)"
                ~foreground:Color.text_primary ~value:contents [] ]
      | _, result ->
          let message = match result with
            | Ok _ -> I18n.t "bug-report.logs/empty"
            | Error () -> I18n.t "bug-report.logs/unavailable" in
          text ~padding:12 ~foreground:Color.text_secondary ~value:message []
    in
    let copy () =
      match Runtime.signal_get snapshot with
      | _, Ok contents ->
          let write =
            try Ui_services.clipboard_write_text contents with exn -> Ui_task.reject exn in
          Ui_effect.task ~scope:ctx.ui_scope write
            ~ok:(fun () -> Toast.success (I18n.t "bug-report.logs/copied"))
            ~error:(fun _ -> Toast.error (I18n.t "bug-report.logs/copy-error"))
      | _, Error () -> ()
    in
    column ~gap:12 ~cross:`stretch
      [ row ~gap:6 ~cross:`center
          [ tab `Native (I18n.t "bug-report.logs/native")
          ; (match repo with
             | Some graph -> tab (`Worker graph) (I18n.t "bug-report.logs/worker")
             | None -> Ui_components.button ~variant:`ghost ~disabled:true
                 ~text:(I18n.t "bug-report.logs/worker") [])
          ; spacer ~grow:1. []
          ; Ui_components.button ~variant:`outline ~size:`sm ~text:(I18n.t "ui/refresh")
              ~on_press:(fun () -> select (fst (Runtime.signal_get snapshot))) []
          ; Ui_components.button ~variant:`outline ~size:`sm ~text:(I18n.t "ui/copy-all")
              ~disabled:(reactive (function _, Ok s -> s = "" | _ -> true) current)
              ~on_press:copy [] ]
      ; Ui_parts.int_prop Lui_protocol.HeightValue
          ~value:(reactive (fun h -> min 440 (int_of_float (h *. 0.55))) viewport)
          (column ~background:Color.surface_canvas ~cross:`stretch
             ~border_color:Color.border_default ~border_width:1 ~corner_radius:8
             [ reactive content current ])
      ])

let body_of name (ms : Model.t Signal.signal) : t =
  match name with
  | "new-graph" | "add-graph" -> New_graph.body ms
  | "settings" -> Settings_page.modal_body ms
  | "plugins" -> Plugins_view.body ms
  | "plugin-report" -> Plugins_view.report_body ms
  | "view-logs" ->
      let read = Option.get Platform.read_app_log in
      reactive ~equal:(fun a b -> a.Model.repo = b.Model.repo)
        (fun m -> logs_body read m.Model.repo) ms
  | "plugin-logs" -> Plugins_view.logs_body ms
  | "plugin-readme" -> Plugin_readme.body ms
  | "plugin-settings" -> Plugins_view.settings_body ms
  | "login" -> Login_view.body ms
  | "import" | "importer" -> Importer.body ms
  | "add-existing-graph" -> Importer.existing_graph_body ()
  | "export" | "export-graph" -> Exporter.body ms
  | "export-page" -> Export_view.body ms
  | "publish-page" -> Publish_view.body ms
  | "sync-server" -> Settings_url_view.sync_body ms
  | "publish-server" -> Settings_url_view.publish_body ms
  | "server-tokens" -> Settings_server_view.tokens_body ms
  | "server-config" -> Settings_server_view.config_body ms
  | "rtc-collaborators" -> Collaborators.body ms

  | "quick-add" -> Quick_add_view.body ms
  | "graph-open" -> Graphs_view.selector ~remove:false ms
  | "graph-remove" -> Graphs_view.selector ~remove:true ms
  | "themes-select" -> Themes_select_view.body ms
  | "shortcuts" -> Help_view.shortcut_help ()
  | _ -> box ~key:("empty-" ^ name) []

(* Named dialogs specialize the shared card recipe with typed constraints. *)
let dialog_spec name =
  match name with
  | "settings" -> 0, (fun _ -> 1024.),
      [ Ui_components.Prop.overflow `hidden
      ; Ui_components.Prop.accessibility_label (I18n.t "nav/settings") ]
  | "plugins" -> 24, (fun viewport -> Float.min 1246. (viewport *. 0.9)),
      [ Ui_components.Prop.max_height_viewport 0.94
      ; Ui_components.Prop.overflow `hidden
      ; Ui_components.Prop.accessibility_label (I18n.t "nav/plugins") ]
  | "view-logs" | "plugin-logs" -> 24, (fun viewport -> Float.min 800. (viewport *. 0.9)), []
  | "sync-server" -> 20, (fun _ -> 500.),
      [Ui_components.Prop.accessibility_label (Settings_url_view.sync_title ())]
  | "publish-server" -> 20, (fun _ -> 500.),
      [Ui_components.Prop.accessibility_label (Settings_url_view.publish_title ())]
  | "server-tokens" -> 24, (fun _ -> 640.),
      [Ui_components.Prop.accessibility_label (I18n.t "server.token/title")]
  | "server-config" -> 24, (fun _ -> 560.),
      [Ui_components.Prop.accessibility_label (I18n.t "server.config/title")]
  | "shortcuts" -> 24, (fun viewport -> Float.min 640. (viewport *. 0.9)),
      [Ui_components.Prop.max_height_viewport 0.86]
  | "plugin-readme" -> 24, Ui_components.dialog_width, [Ui_components.Prop.max_height_viewport 0.86]
  | "export" | "export-graph" | "export-page" ->
      20, (fun _ -> if name = "export-page" then 640. else 560.),
      Ui_components.Prop.max_height_viewport 0.92 ::
      (if Platform.desktop && name = "export-page" then
         [Ui_components.Prop.transition "all 0ms"]
       else [])
  | "new-graph" | "add-graph" -> 24, (fun _ -> 500.), []
  | "login" -> 24, (fun viewport ->
      if viewport >= 640. then 490. else viewport *. 0.7 +. 50.),
      [Ui_components.Prop.padding_top 0]
  | _ -> 24, Ui_components.dialog_width, []

(* cljs shui/dialog-open! :title — h2.ui__dialog-title (omitted when none) *)
let title_of = function
  | "view-logs" -> I18n.t "bug-report.logs/title"
  | "export" | "export-graph" -> I18n.t "export/graph"
  | "new-graph" | "add-graph" -> (I18n.t "graph/create-new")
  | "add-existing-graph" -> I18n.t "graph.add-existing/action"
  | "server-tokens" -> I18n.t "server.token/title"
  | "server-config" -> I18n.t "server.config/title"
  | "shortcuts" -> I18n.t "help.shortcuts/label"
  | _ -> ""

(* dialog kind: scrim + centered card + focus trap + outside/Escape
   dismiss all come from the platform; children mount in
   .lui-dialog-body which stacks them (grid-area 1/1) so the close
   button overlays the content column. *)
let dialog_view name (ms : Model.t Signal.signal) : t =
  let title = title_of name in
  let padding, width, binds = dialog_spec name in
  Ui_components.with_props binds
    (Ui_components.dialog ~key:("dlg-" ^ name) ~padding ~width
       ~style_class:("ls-dialog-" ^ name)
       ~data_attrs:
         (if title = "" && name <> "export-page" then []
         else [ ("aria-labelledby", "ls-dialog-title-" ^ name) ])
       ~on_dismiss:(fun _ -> Dialogs_state.close_named name)
       ( [ (* no ~grow — the dialog hugs its content height instead of
              filling the window *)
           column ~key:("dlg-m-" ^ name)
             ~gap:(if title = "" then 0 else 16) ~cross:`stretch
             ( (if title = "" then []
               else
                 [ (* cljs shui dialog title: text-lg font-semibold
                      leading-none tracking-tight (+ tailwind preflight
                      margin reset) *)
                   heading ~key:("dlg-t-" ^ name) ~level:`h2
                     ~font_size:"1.125rem" ~font_weight:600 ~line_height:"1"
                     ~data_attrs:
                       [ ("style", "letter-spacing:-0.01em;margin:0") ]
                     ~style_class:"ui__dialog-title" ~value:title
                     ~accessibility_identifier:("ls-dialog-title-" ^ name) [] ])
               @ [ (* These dialogs keep their controls outside the content scroller. *)
                   (if name = "settings" || name = "view-logs" then body_of name ms
                    else scroll ~key:("dlg-s-" ^ name)
                      ~style_class:"ui__dialog-main-content" ~orientation:`vertical
                      ~grow:1. ~min_height:0
                      ~data_attrs:
                        (if name = "login"
                         then [ ("style", "padding:0;position:relative") ]
                         else [])
                      [ body_of name ms ])
                 ] ) ]
         @ (if name = "graph-open" || name = "graph-remove" then []
            else [ dialog_close ~key:"dlg-close" (fun () -> Dialogs_state.close_named name) ]) ))

let confirm_checkbox_view ~key (c : Dialogs_state.confirm_checkbox) =
  let toggle () = Runtime.signal_set c.cc_checked (not (Runtime.signal_get c.cc_checked)) in
  row ~key ~cross:`center ~gap:4 ~margin_bottom:16
    [ Ui_components.checkbox ~key:(key ^ "-input")
        ~accessibility_identifier:c.cc_id ~data_attrs:[ "aria-label", c.cc_label ]
        ~style_class:"ui__checkbox"
        ~checked_signal:(Signal.value c.cc_checked)
        ~on_toggle:(Runtime.signal_set c.cc_checked) []
    ; Ui_components.with_props [ Ui_components.Prop.opacity 0.7 ]
        (text ~key:(key ^ "-label") ~font_size:"0.875rem" ~value:c.cc_label
           ~on_press:(fun _ -> toggle ()) []) ]

(* cljs AlertDialog (shui dialog-confirm!): outside presses do NOT
   dismiss — Escape and the footer buttons are the only way out *)
let confirm_view (c : Dialogs_state.confirm) =
  Ui_components.alert_dialog_overlay ~key:"cfrm-ov"
    [ Ui_components.alert_dialog_content ~key:"cfrm"
        (* cljs ui__alert-dialog-content renders
           div[role='alertdialog'][aria-modal] — e2e confirms via
           `div[role='alertdialog'] button:text('Confirm')` *)
        ~data_attrs:
          ([ ("role", "alertdialog"); ("aria-modal", "true") ]
           @ if c.title = "" then [ ("aria-label", c.desc) ]
               else [ ("aria-labelledby", "ls-confirm-title") ])
        ( (if c.title = "" then
             (if c.desc = "" then []
              else [ Ui_components.alert_dialog_main_content ~key:"cfrm-d"
                       [ paragraph ~key:"cfrm-dp" ~value:c.desc [] ] ])
           else
             [ Ui_components.alert_dialog_header ~key:"cfrm-h"
                 ([ heading ~key:"cfrm-t" ~level:`h2
                     ~font_size:"1.125rem" ~font_weight:600
                     ~line_height:"1.75rem"
                     ~foreground:"var(--lx-gray-12, var(--ls-primary-text-color, hsl(var(--foreground))))"
                     ~style_class:"ui__alert-dialog-title"
                     ~value:c.title
                     ~accessibility_identifier:"ls-confirm-title" [] ]
                  @ if c.desc = "" then []
                    else [ paragraph ~key:"cfrm-dp"
                       ~font_size:"0.875rem" ~line_height:"1.25rem"
                       ~foreground:"hsl(var(--muted-foreground))"
                       ~style_class:"ls-confirm-desc"
                       ~value:c.desc [] ]) ] )
        @ (match c.warning with
           | None -> []
           | Some warning ->
               [ paragraph ~key:"cfrm-warning" ~font_size:"0.875rem"
                   ~line_height:"1.25rem" ~value:warning [] ])
        @ (if c.details = "" then [] else
            [ scroll ~key:"cfrm-details" ~orientation:`vertical ~max_height:200
                [ text ~key:"cfrm-paths" ~value:c.details ~white_space:`pre_wrap [] ] ])
        @ (match c.Dialogs_state.checkbox with
           | None -> []
           | Some checkbox -> [ confirm_checkbox_view ~key:"cfrm-checkbox" checkbox ])
        @ (match c.Dialogs_state.custom_content with
           | None -> []
           | Some content -> [ content () ])
        @ [ (* cljs dialog-confirm footer buttons are :size :sm *)
            Ui_components.alert_dialog_footer ~key:"cfrm-f"
              [ Ui_components.button ~key:"cfrm-cancel"
                  ~size:`sm ~variant:`outline ~text:c.Dialogs_state.cancel_label
                  ~autofocus:(not c.autofocus_confirm)
                  ~on_press:(fun _ -> Dialogs_state.close_confirm ()) []
              ; (* cljs alert dialog focuses the confirm action on open *)
                Ui_components.button ~key:"cfrm-ok" ~size:`sm
                  ~variant:(if c.destructive then `destructive else `primary)
                  ~text:c.Dialogs_state.confirm_label
                  ~autofocus:c.autofocus_confirm
                  ~on_press:(fun _ -> Dialogs_state.confirm ()) [] ] ] ) ]
let file_graph_fields (form : Dialogs_state.file_graph_options) =
  let hint value =
    text ~font_size:"12px" ~line_height:"17px" ~white_space:`normal
      ~foreground:Ui_components.control_secondary ~value [] in
  let toggle label field =
    row ~cross:`center ~gap:8
      [ Ui_components.checkbox ~label ~checked_signal:(Signal.value field)
          ~on_toggle:(Runtime.signal_set field) []
      ; text ~font_size:"13px" ~font_weight:500 ~value:label ~white_space:`normal
          ~on_press:(fun _ -> Runtime.signal_set field (not (Signal.get_state field))) [] ] in
  let names ?disabled_signal label placeholder field =
    column ~gap:4
      [ text ~font_size:"13px" ~value:label ~white_space:`normal []
      ; Ui_components.form_input ~height:32 ~margin_vertical:0 ~label ~placeholder
          ?disabled_signal ~text_signal:(Signal.value field) ~on_input:(Signal.set field) [] ] in
  column ~gap:12 ~min_width:0
    [ toggle (I18n.t "import/extract-inline-code-snippets") form.extract_code
    ; column ~gap:4
        [ toggle (I18n.t "import/all-tags") form.all_tags
        ; hint (I18n.t "import/all-tags-desc") ]
    ; column ~gap:4
        [ names ~disabled_signal:(Signal.value form.all_tags) (I18n.t "import/specific-tags")
            (I18n.t "import/tag-classes-placeholder") form.tags
        ; hint (I18n.t "import/tags-case-insensitive") ]
    ; toggle (I18n.t "import/remove-inline-tags") form.remove_tags
    ; names (I18n.t "import/property-value-tags") (I18n.t "import/property-classes-placeholder")
        form.properties
    ; names (I18n.t "import/property-value-tag-parents")
        (I18n.t "import/property-parent-classes-placeholder") form.parents
    ; hint (I18n.t "import/properties-case-insensitive-commas") ]

(* Prompt body — mounted inside a dialog kind in [render]; outside
   presses and Escape dismiss through ~on_dismiss. *)
let prompt_body (p : Dialogs_state.prompt) : t =
 Lui_elements.scoped (fun ctx ->
  let value = Signal.state ctx.Lui_ui.ui_scheduler p.default_value in
  let submit () =
    Dialogs_state.submit_prompt (Runtime.signal_get value)
  in
  match p.preview with
  | Some preview ->
      let summary =
        text ~value:preview.summary ~font_size:"14px" ~line_height:"20px" ~grow:1.
          ~min_width:0 ~white_space:`nowrap ~text_overflow:`ellipsis ~overflow:`hidden
          ~foreground:"var(--lx-gray-11, var(--ls-primary-text-color))" [] in
      column ~key:"prmt-preview" ~gap:16 ~min_width:0
        [ row ~gap:10 ~cross:`center ~min_width:0 ~margin_right:22
            [ (match preview.logo with
               | Some url -> image ~url ~alt:"" ~width:28 ~height:28 ~corner_radius:6 []
               | None -> Logseq_el.nothing)
            ; heading ~level:`h2 ~value:preview.heading ~font_size:"18px" ~line_height:"24px"
                ~font_weight:600 ~margin:0 ~min_width:0 ~white_space:`normal
                ~accessibility_identifier:"ls-prompt-title" ~style_class:"ls-prompt-headline" [] ]
        ; (match preview.change_file with
           | None -> summary
           | Some change ->
             row ~gap:8 ~min_width:0 ~cross:`center ~padding_horizontal:10 ~padding_vertical:6
               ~corner_radius:8 ~background:"var(--lx-gray-03, hsl(var(--muted)))"
               [ icon ~name:(`app "file") ~point_size:17
                   ~foreground:"var(--lx-gray-11, var(--ls-primary-text-color))" []
               ; summary
               ; Ui_components.button ~key:"change-file" ~variant:`ghost ~size:`sm
                   ~text:(I18n.t "import/change-file")
                   ~on_press:(fun () -> change (Runtime.signal_get value)) [] ])
        ; (match preview.file_graph with
           | None -> Logseq_el.nothing
           | Some form ->
               let height = int_of_float (Ui_services.dom_viewport_height ()) in
               scroll ~orientation:`vertical ~max_height:(max 160 (min 480 (height - 304))) ~min_height:0
                 [column ~gap:12 ~min_width:0 ~padding:4
                    [ (if preview.details = "" then Logseq_el.nothing else
                         column ~padding:10 ~corner_radius:8 ~background:"var(--lx-gray-03, hsl(var(--muted)))"
                           [text ~value:preview.details ~white_space:`pre_wrap ~font_size:"13px" ~line_height:"19px" []])
                    ; file_graph_fields form ]])
        ; column ~min_width:0 ~gap:6
            [ text ~value:p.title ~font_size:"13px" ~font_weight:500 []
            ; Ui_components.form_input ~key:"prmt-in" ~height:36 ~min_height:36 ~min_width:0
                ~margin_vertical:0 ~label:p.title ~autofocus:(preview.details = "") ~placeholder:p.placeholder
                ~style_class:"form-input ls-prompt-input" ~text:(reactive (Signal.value value))
                ~on_input:(Signal.set value) ~on_submit:(fun _ -> submit ()) [] ]
        ; row ~main:`end_ ~gap:8
            [ Ui_components.button ~variant:`outline ~size:`sm ~height:34 ~text:(I18n.t "ui/cancel")
                ~autofocus:(preview.details <> "") ~on_press:Dialogs_state.dismiss_prompt []
            ; Ui_components.button ~key:"prmt-ok" ~variant:`primary ~size:`sm ~height:34
                ~text:p.submit_label ~on_press:submit [] ] ]
  | None ->
    column ~key:"prmt-box"
      ( (if p.desc = "" then
           [ heading ~key:"prmt-h" ~level:`h3
               ~line_height:"1.5rem" ~font_weight:500
               ~style_class:"ls-prompt-headline" ~value:p.title
               ~data_attrs:[ ("style", "padding-bottom:0.5rem") ]
               ~accessibility_identifier:"ls-prompt-title" []
           ]
         else
           (* cljs pdf-password-input: title + desc headline *)
           [ text ~key:"prmt-t" ~value:p.title []
           ; heading ~key:"prmt-h" ~level:`h3
               ~line_height:"1.5rem" ~font_weight:500
               ~style_class:"ls-prompt-headline" ~value:p.desc
               ~data_attrs:[ ("style", "padding-bottom:0.5rem") ]
               ~accessibility_identifier:"ls-prompt-title" []
           ])
      @ [ (if p.secure then
             Ui_components.with_props
               [Ui_components.Prop.margin_top 4; Ui_components.Prop.margin_bottom 16]
               (Ui_components.secure_field ~key:"prmt-in" ~height:38 ~min_height:38
                 ~corner_radius:4 ~autofocus:true ~label:p.title ~placeholder:p.placeholder
                 ~text:(reactive (Signal.value value))
                 ~style_class:"form-input ls-prompt-input"
                 ~on_input:(Signal.set value) ~on_submit:(fun _ -> submit ()) [])
           else if p.multiline then
             Ui_components.textarea ~key:"prmt-in"
               ~text:(reactive (Signal.value value))
               ~placeholder:p.placeholder ~height:240 ~autofocus:true
               ~style_class:"ls-prompt-input"
               ~on_input:(function text -> Signal.set value text) []
           else Ui_components.with_props
             [Ui_components.Prop.font_size "14px"; Ui_components.Prop.line_height "20px";
              Ui_components.Prop.margin_top 4; Ui_components.Prop.margin_bottom 16]
            (Ui_components.form_input ~key:"prmt-in" ~height:38 ~min_height:38 ~corner_radius:4
            ~text:(reactive (Signal.value value))
            ~placeholder:p.placeholder
            ~style_class:"form-input ls-prompt-input"
            ~autofocus:true
            ~on_input:(fun ev ->
              match ev with
              | s ->
                  Signal.set value s)
            ~on_submit:(fun _ -> submit ())
            []))
        ; row ~gap:0 [Ui_components.button ~key:"prmt-ok" ~size:`sm
            ~variant:`primary ~text:p.submit_label
            ~on_press:(fun _ -> submit ()) []] ] ))

(* pdf docinfo modal (cljs docinfo-display): `<strong>key::</strong>
   <i>json</i>` run pairs inside #pdf-docinfo; the footer Copy all
   writes the flattened text and closes. The card rides a `dialog`
   kind — scrim, centering, focus trap and Escape/outside dismiss all
   come from the platform. *)
let docinfo_view (di : Dialogs_state.docinfo) : t =
  Ui_components.dialog ~key:"dlg-pdf-docinfo" ~padding:24
    ~style_class:"ls-dialog-pdf-docinfo"
    ~on_dismiss:(fun _ -> Dialogs_state.close_docinfo ())
    [ column ~key:"di-m" ~min_height:0
        [ scroll ~key:"di-s" ~style_class:"ui__dialog-main-content"
            ~orientation:`vertical ~grow:1. ~min_height:0
            [ column ~key:"di-b" ~style_class:"extensions__pdf-doc-info"
                ~accessibility_identifier:"pdf-docinfo" ~gap:8
                [ column ~key:"di-it" ~style_class:"inner-text" ~gap:0
                    (List.mapi
                       (fun i (k, v) ->
                         Ui_components.with_props
                           [ Ui_components.Prop.flex_wrap `wrap ]
                           (row ~key:("di-r" ^ string_of_int i) ~gap:0 ~cross:`start
                              [ text ~key:"k" ~as_:`Strong ~value:k []
                              ; text ~key:"v" ~as_:`I ~value:v ~grow:1. ~min_width:0 [] ]))
                       di.di_rows)
                ; row ~key:"di-f" ~main:`center ~cross:`center
                    [ Ui_components.button ~key:"di-copy"
                        ~size:`sm ~variant:`primary
                        ~text:(I18n.t "ui/copy-all")
                        ~on_press:(fun _ ->
                          Ui_services.clipboard_copy di.di_text;
                          Toast.success (I18n.t "notification/copied");
                          Dialogs_state.close_docinfo ()) [] ] ] ] ]
    ; dialog_close ~key:"di-close" Dialogs_state.close_docinfo ]

let pdf_asset_view (form : Dialogs_state.pdf_asset_form) : t =
 Lui_elements.scoped (fun ctx ->
  let scheduler = ctx.Lui_ui.ui_scheduler in
  let title = Signal.state scheduler form.title in
  let source = Signal.state scheduler form.source in
  let error = Signal.state scheduler "" in
  let saving = Signal.state scheduler false in
  let current () =
    match (Dialogs_state.value ()).pdf_asset with
    | Some active -> active == form
    | None -> false
  in
  let update field value =
    Signal.set field value;
    Signal.set error ""
  in
  let submit () =
    let title = String.trim (Runtime.signal_get title) in
    let source = String.trim (Runtime.signal_get source) in
    if current () && not (Runtime.signal_get saving)
       && title <> "" && source <> "" then begin
      Signal.set saving true;
      Signal.set error "";
      ignore
        (Js.Promise.then_
           (fun result ->
             if current () then begin
               match result with
               | Ok uuid ->
                   Dialogs_state.close_pdf_asset ();
                   Option.iter form.on_created uuid
               | Error message ->
                   Signal.set saving false;
                   Signal.set error message
             end;
             Js.Promise.resolve ())
           (form.create ~current ~title ~source))
    end
  in
  let title_label = I18n.t "asset/title-label" in
  let source_label = I18n.t "asset/external-url-label" in
  let clipped_field ?grow field =
    (* The native renderer can draw long values beyond the input. Leave
       room for its focus ring inside the clip. *)
    Ui_components.with_props [ Ui_components.Prop.overflow `hidden ]
      (column ?grow ~min_width:0 ~cross:`stretch ~padding:4 [ field ])
  in
  let node =
    Ui_components.dialog ~key:"dlg-pdf-asset" ~width:(fun _ -> 520.)
      ~text:(I18n.t "asset/create-title")
      ~on_dismiss:(fun _ -> Dialogs_state.close_pdf_asset ())
      [ column ~key:"pdf-asset-form" ~cross:`stretch ~gap:12
          [ heading ~key:"pdf-asset-heading" ~level:`h2 ~font_size:"1.125rem"
              ~font_weight:600 ~value:(I18n.t "asset/create-title") []
          ; paragraph ~key:"pdf-asset-warning"
              ~value:(I18n.t "pdf/register-local-asset-description") []
          ; column ~gap:4 ~cross:`stretch
              [ text ~value:title_label []
              ; clipped_field
                  (Ui_components.form_input ~key:"pdf-asset-title" ~height:36
                     ~min_width:0 ~label:title_label ~autofocus:true
                     ~text:(reactive (Signal.value title))
                     ~disabled:(reactive (Signal.value saving))
                     ~on_input:(update title) ~on_submit:(fun _ -> submit ()) []) ]
          ; column ~gap:4 ~cross:`stretch
              [ text ~value:source_label []
              ; row ~gap:8 ~cross:`center
                  [ clipped_field ~grow:1.
                      (Ui_components.form_input ~key:"pdf-asset-source" ~height:36
                         ~min_width:0 ~label:source_label
                         ~text:(reactive (Signal.value source))
                         ~disabled:(reactive (Signal.value saving))
                         ~on_input:(update source) ~on_submit:(fun _ -> submit ()) [])
                  ; Ui_components.button ~key:"pdf-asset-picker" ~size:`sm
                      ~min_width:144
                      ~variant:`outline ~text:(I18n.t "asset/select-from-disk")
                      ~disabled:(reactive (Signal.value saving))
                      ~on_press:(fun _ ->
                        form.pick_source (fun path ->
                            if current () && not (Runtime.signal_get saving) then
                              update source path)) [] ] ]
          ; if_ ~test:(reactive (( <> ) "") (Signal.value error))
              (paragraph ~key:"pdf-asset-error"
                 ~data_attrs:[ "role", "alert" ]
                 ~value:(reactive (Signal.value error)) [])
          ; row ~main:`end_ ~gap:8
              [ Ui_components.button ~key:"pdf-asset-cancel" ~size:`sm
                  ~variant:`outline ~text:(I18n.t "ui/cancel")
                  ~on_press:(fun _ -> Dialogs_state.close_pdf_asset ()) []
              ; Ui_components.button ~key:"pdf-asset-create" ~size:`sm
                  ~variant:`primary ~text:(I18n.t "ui/create")
                  ~disabled:(reactive (fun title source saving ->
                      saving || String.trim title = "" || String.trim source = "")
                    (Signal.value title) (Signal.value source) (Signal.value saving))
                  ~on_press:(fun _ -> submit ()) [] ] ]
      ; dialog_close ~key:"pdf-asset-close" Dialogs_state.close_pdf_asset ]
  in
  node)

let tag_view (tag : Dialogs_state.tag) : t =
  Ui_components.dialog ~key:("tag-dialog-" ^ tag.uuid) ~padding:32
    ~style_class:"ls-dialog-block"
    ~data_attrs:[ "data-dismiss-on-backdrop", "true"
                ; "data-dismiss-on-escape", "false" ]
    ~on_dismiss:Dialogs_state.close_tag
    [ column ~gap:16
        [ heading ~level:`h1 ~value:tag.title []
        ; Properties_area.tag_dialog_area ~scope:"tag-dialog"
            ~uuid:tag.uuid ~db_id:tag.db_id ~title:tag.title
        ; Properties_dialog.dialog_host_view ]
    ; dialog_close ~key:"tag-dialog-close" Dialogs_state.close_tag ]

let render ?(quick_capture = false) (ms : Model.t Signal.signal) : t =
 Lui_elements.scoped (fun ctx ->
  Dialogs_state.ensure ctx;
  Dialogs_state.init ();
  let ds = Dialogs_state.signal () in
  (keyed ~source:(reactive (fun (d : Dialogs_state.t) ->
      if quick_capture then List.filter (( <> ) (Dialogs_state.Named "quick-add")) d.order
      else d.order) ds)
    ~key:Fun.id ~cmp:Stdlib.compare
    ~mount:(fun layer_signal ->
      let layer = Signal.get layer_signal in
      let close () = match layer with
        | Dialogs_state.Named name -> Dialogs_state.close_named name
        | Dialogs_state.Confirm -> Dialogs_state.close_confirm ()
        | Dialogs_state.Prompt -> Dialogs_state.dismiss_prompt ()
        | Dialogs_state.Pdf_asset -> Dialogs_state.close_pdf_asset ()
        | Dialogs_state.Ui_request -> Dialogs_state.close_top ()
        | Dialogs_state.Docinfo -> Dialogs_state.close_docinfo ()
        | Dialogs_state.Tag -> Dialogs_state.close_tag ()
      in
      (match layer with
      | Dialogs_state.Named name -> dialog_view name ms
      | Dialogs_state.Prompt ->
          reactive ~equal:(fun a b -> a.Dialogs_state.prompt == b.Dialogs_state.prompt)
            (fun d -> match d.Dialogs_state.prompt with
              | Some p ->
                  let padding, width = match p.preview with
                    | Some _ -> 20, (fun _ -> 460.)
                    | None -> 24, Ui_components.dialog_width in
                  Ui_components.dialog ~key:"dlg-prompt" ~padding ~width
                    ~style_class:"ls-dialog-prompt"
                    ~data_attrs:[ ("aria-labelledby", "ls-prompt-title") ]
                    ~on_dismiss:(fun _ -> Dialogs_state.dismiss_prompt ())
                    [ prompt_body p
                    ; dialog_close ~key:"prmt-close" Dialogs_state.dismiss_prompt ]
              | None -> Logseq_el.nothing) ds
      | Dialogs_state.Pdf_asset ->
          reactive ~equal:(fun a b -> a.Dialogs_state.pdf_asset == b.Dialogs_state.pdf_asset)
            (fun d -> match d.Dialogs_state.pdf_asset with
              | Some form -> pdf_asset_view form
              | None -> Logseq_el.nothing) ds
      | Dialogs_state.Docinfo ->
          reactive ~equal:(fun a b -> a.Dialogs_state.docinfo == b.Dialogs_state.docinfo)
            (fun d -> match d.Dialogs_state.docinfo with
              | Some di -> docinfo_view di
              | None -> Logseq_el.nothing) ds
      | Dialogs_state.Tag ->
          reactive ~equal:(fun a b -> a.Dialogs_state.tag = b.Dialogs_state.tag)
            (fun d -> match d.Dialogs_state.tag with
            | Some tag -> tag_view tag
            | None -> Logseq_el.nothing) ds
      | Dialogs_state.Confirm | Dialogs_state.Ui_request ->
          let view = match layer with
            | Dialogs_state.Confirm ->
                reactive ~equal:(fun a b -> a.Dialogs_state.confirm == b.Dialogs_state.confirm)
                  (fun d -> match d.Dialogs_state.confirm with
                    | Some c -> confirm_view c | None -> Logseq_el.nothing) ds
            | Dialogs_state.Ui_request ->
                reactive ~equal:(fun a b -> a.Dialogs_state.ui_request == b.Dialogs_state.ui_request)
                  (fun d -> match d.Dialogs_state.ui_request with
                    | Some r -> Ui_requests.view r | None -> Logseq_el.nothing) ds
            | _ -> Logseq_el.nothing
          in
          (* Custom dialog chrome (confirm/e2ee) still rides a cover
             popover for the layer owner and Escape dispatch. *)
          Ui_parts.viewport_cover
            (popover ~transition:Ui_components.popover_transition ~style_class:"ls-dialog-layer"
               ?data_attrs:(if layer = Dialogs_state.Confirm
                 then Some [ "data-overlay-modal", "true" ] else None)
               ?background:(if layer = Dialogs_state.Confirm then Some "transparent" else None)
               ?border_width:(if layer = Dialogs_state.Confirm then Some 0 else None)
               ~on_dismiss:(fun _ -> close ()) [ view ]))
      )))
