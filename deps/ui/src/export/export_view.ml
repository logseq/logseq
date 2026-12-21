(* export-blocks dialog body — cljs components/export.cljs :export-blocks.
   Format tabs + persisted text-transform options drive a signal-bound
   preview; every change re-runs the export. *)

open Lui_elements

module S = Export_state
module P = Export_page

let in_text st = st.S.fmt = S.Text

let in_structured st =
  match st.S.fmt with S.Text | S.Opml | S.Html -> true | S.Edn | S.Png | S.Pdf -> false

let st_sig ctx = Signal.value (S.st ctx)

(* visibility:hidden parity — the option keeps its layout slot when the
   format tab hides it. Opacity plus inertness is the typed equivalent on
   backends that do not implement utility CSS visibility. *)
let shown ctx show (elem : t) : t =
  box
    ~opacity:(reactive (fun (st : S.t) -> if show st then 1. else 0.) (st_sig ctx))
    ~inert:(reactive (fun (st : S.t) -> not (show st)) (st_sig ctx))
    [ elem ]

(* shui/checkbox -> checkbox kind; the kind draws its own check
   indicator, so the cljs check svg child is gone *)
let checkbox ctx ~key ~show ~on ~on_toggle ?text () =
  shown ctx show
    (Ui_components.checkbox ~key ~style_class:"ui__checkbox"
       ~checked:(reactive on (st_sig ctx))
       ~on_toggle:(fun _ -> on_toggle ())
       ?text [])

(* cljs <select>/<option> -> select trigger + anchored dropdown_menu of
   menu_items (same pattern as settings rows); the select label tracks
   the current option *)
let select_el ctx ~key ~show ~value ~options ~on_change =
  let st_sig = st_sig ctx in
  let open_st = Signal.state ctx.Lui_ui.ui_scheduler false in
  let label_of v =
    match List.assoc_opt v options with Some l -> l | None -> v
  in
  let close () =
    Signal.set open_st false;
    Runtime.flush ()
  in
  shown ctx show
    (box ~key:(key ^ "-w")
       [ select ~key
           ~text:(reactive (fun st -> label_of (value st)) st_sig)
           ~on_press:(fun _ ->
             Signal.set open_st (not (Runtime.signal_get open_st));
             Runtime.flush ())
           []
       ; reactive (fun open_ ->
             if open_ then
               Ui_components.menu_card ~key:(key ^ "-m") ~anchor:`below
                 ~anchor_alignment:`start
                 ~cls:"ls-select-content"
                 ~on_dismiss:(fun _ -> close ())
                 (List.map
                    (fun (v, label) ->
                      Ui_components.dropdown_menu_item ~key:(key ^ "-mi-" ^ v) ~text:label
                        ~selection_placement:`leading ~min_height:32
                        ~selected:(v = value (S.cur (S.st ctx)))
                        ~on_press:(fun _ ->
                          on_change v;
                          close ())
                        [])
                    options)
             else spacer ~key:(key ^ "-mx") [])
           (Signal.value open_st)
       ])

let indent_select ctx =
  select_el ctx ~key:"export-indent" ~show:in_text
    ~value:(fun st -> st.S.indent_style)
    ~options:
      [ ("dashes", I18n.t "export/indent-style-dashes")
      ; ("spaces", I18n.t "export/indent-style-spaces")
      ; ("no-indent", I18n.t "export/indent-style-none") ]
    ~on_change:(fun v ->
      let st = S.st ctx in
      P.opt_change st (fun s -> { s with indent_style = v }))

let level_select ctx =
  select_el ctx ~key:"export-level" ~show:in_structured
    ~value:(fun st ->
      match st.S.level_lte with None -> "all" | Some n -> string_of_int n)
    ~options:
      (("all", "all")
      :: List.init 9 (fun i ->
             (string_of_int (i + 1), string_of_int (i + 1))))
    ~on_change:(fun v ->
      let st = S.st ctx in
      P.opt_change st (fun s ->
          { s with
            level_lte =
              (if v = "all" then None else int_of_string_opt v) }))

let removal st k = List.mem k st.S.remove_options

let toggle_removal ctx k =
  let st = S.st ctx in
  P.opt_change st (fun s ->
      { s with
        remove_options =
          (if List.mem k s.remove_options then
             List.filter (fun x -> x <> k) s.remove_options
           else s.remove_options @ [ k ]) })

let fmt_btn ctx key label fmt =
  Ui_components.button ~key ~variant:`primary ~size:`sm ~width:80
    ~style_class:"ui__button as-solid" ~text:label
    ~on_press:(fun _ -> P.set_fmt (S.st ctx) fmt)
    []

let copy_save_row ctx =
  let waiting (st : S.t) = match st.fmt with
    | S.Png -> st.png = None && not st.png_ready
    | S.Pdf -> st.pdf_status <> S.Pdf_ready
    | _ -> st.content = None in
  row ~key:"export-btns" ~gap:24 ~style_class:"export-btns" ~margin_top:4
    [ shown ctx (fun st -> st.S.fmt <> S.Pdf)
        (Ui_components.button ~key:"export-copy" ~variant:`primary ~size:`sm
           ~style_class:"ui__button as-solid"
           ~disabled:(reactive waiting (st_sig ctx))
           ~on_press:(fun _ ->
             match (S.cur (S.st ctx)).S.fmt with
             | S.Png -> P.copy_png (S.st ctx)
             | _ -> P.copy (S.st ctx))
           ~text:(reactive
                (fun (st : S.t) ->
                  if st.copied then I18n.t "export/copied-to-clipboard"
                  else I18n.t "ui/copy-to-clipboard")
                (st_sig ctx)) [])
    ; Ui_components.button ~key:"export-save" ~variant:`primary ~size:`sm
        ~style_class:"ui__button as-solid"
        ~disabled:(reactive waiting (st_sig ctx))
        ~text:(I18n.t "export/save-to-file")
        ~on_press:(fun _ -> P.save_to_file (S.st ctx))
        [] ]

let options_rows ctx =
  box ~key:"export-opts" ~style_class:"export-opts"
    ~margin_top:(-6)
    [ row ~key:"row-indent" ~cross:`center ~gap:16 ~min_height:46
        [ shown ctx in_text
            (label ~key:"indent-l"
               ~value:(I18n.t "export/indent-style-label") [])
        ; indent_select ctx ]
    ; row ~key:"row-rm" ~cross:`center ~gap:16 ~min_height:24
        [ checkbox ctx ~key:"cb-page-ref" ~show:in_structured
            ~on:(fun st -> removal st "page-ref")
            ~on_toggle:(fun () -> toggle_removal ctx "page-ref")
            ~text:(I18n.t "export/page-ref-text") ()
        ; checkbox ctx ~key:"cb-emphasis" ~show:in_structured
            ~on:(fun st -> removal st "emphasis")
            ~on_toggle:(fun () -> toggle_removal ctx "emphasis")
            ~text:(I18n.t "export/remove-emphasis") ()
        ; checkbox ctx ~key:"cb-tag" ~show:in_structured
            ~on:(fun st -> removal st "tag")
            ~on_toggle:(fun () -> toggle_removal ctx "tag")
            ~text:(I18n.t "export/remove-tags") () ]
    ; row ~key:"row-nl" ~cross:`center ~gap:16 ~min_height:24
        [ checkbox ctx ~key:"cb-newline" ~show:in_text
            ~on:(fun st -> st.S.newline_after_block)
            ~on_toggle:(fun () ->
              P.opt_change (S.st ctx) (fun s ->
                  { s with newline_after_block = not s.newline_after_block }))
            ~text:(I18n.t "export/newline-after-block") ()
        ; checkbox ctx ~key:"cb-property" ~show:in_text
            ~on:(fun st -> removal st "property")
            ~on_toggle:(fun () -> toggle_removal ctx "property")
            ~text:(I18n.t "export/remove-properties") () ]
    ; row ~key:"row-open" ~cross:`center ~min_height:24
        [ checkbox ctx ~key:"cb-open" ~show:in_structured
            ~on:(fun st -> st.S.open_blocks_only)
            ~on_toggle:(fun () ->
              P.opt_change (S.st ctx) (fun s ->
                  { s with open_blocks_only = not s.open_blocks_only }))
            ~text:(I18n.t "export/open-blocks-only") () ]
    ; row ~key:"row-level" ~cross:`center ~gap:8 ~min_height:46
        [ shown ctx in_structured
            (label ~key:"level-l" ~value:(I18n.t "export/level-lte") [])
        ; level_select ctx ] ]

(* cljs PNG preview: loading spinner until the blob lands, then
   img#export-preview shows it — overlay stacks the spinner on the img *)
let png_preview ctx =
  overlay ~key:"export-preview-png" ~height:384 ~alignment:`center
    [ (* the kind's pixels img hides while ~url is empty; export_page.ml
         still pokes src on the inner .lui-image-pixels through the
         #export-preview wrapper id, and the outer box fades until a
         blob lands (opacity:0 keeps layout like visibility:hidden did) *)
      box ~key:"export-preview-wrap"
        ~opacity:
          (reactive
             (fun (st : S.t) -> if st.S.png_ready then 1. else 0.)
             (st_sig ctx))
        [ image ~key:"export-preview-img"
            ~accessibility_identifier:"export-preview"
            ~alt:(I18n.t "export/preview-alt")
            ~url:
              (reactive
                 (fun (st : S.t) -> Option.value st.png_url ~default:"")
                 (st_sig ctx))
            ~max_height:352 ~margin_vertical:16 [] ]
    ; if_
        ~test:
          (Logseq_el.own ctx
             (Signal.map (fun (st : S.t) -> not st.S.png_ready) (st_sig ctx)))
        (icon ~key:"png-loading" ~name:(`app "loader-2") []) ]

let pdf_ready_visual (st : S.t) =
  match st.S.pdf_preview_url with
  | Some url ->
      image ~key:"export-preview-pdf-img"
        ~accessibility_identifier:"export-pdf-preview"
        ~alt:(I18n.t "export/preview-alt")
        ~url ~max_height:304 []
  | None -> icon ~key:"pdf-ready" ~name:(`app "file-type-pdf") []

let pdf_preview ctx =
  box ~key:"export-preview-pdf" ~height:384 ~main:`center ~cross:`center
    [ reactive
        (fun (st : S.t) ->
          match st.S.pdf_status with
          | S.Pdf_loading ->
              column ~key:"pdf-loading" ~gap:12 ~cross:`center
                [ icon ~key:"pdf-loading-icon" ~name:(`app "loader-2") []
                ; text ~key:"pdf-loading-text"
                    ~value:(I18n.t "export/pdf-generating") [] ]
          | S.Pdf_error ->
              column ~key:"pdf-error" ~gap:12 ~cross:`center
                [ icon ~key:"pdf-error-icon" ~name:(`app "file-type-pdf") []
                ; text ~key:"pdf-error-text"
                    ~value:(I18n.t "export/pdf-failed") []
                ; Ui_components.button ~key:"pdf-retry" ~variant:`outline
                    ~size:`sm ~text:(I18n.t "ui/retry")
                    ~on_press:(fun _ -> P.regen (S.st ctx)) [] ]
          | S.Pdf_ready ->
              column ~key:"pdf-ready" ~gap:8 ~cross:`center
                [ pdf_ready_visual st
                ; text ~key:"pdf-ready-text"
                    ~font_size:"0.8125rem"
                    ~foreground:"var(--lx-gray-11, var(--rx-gray-11))"
                    ~value:(I18n.t "export/pdf-ready") [] ]
          | S.Pdf_idle ->
              column ~key:"pdf-idle" ~gap:12 ~cross:`center
                [ icon ~key:"pdf-idle-icon" ~name:(`app "file-type-pdf") [] ])
        (st_sig ctx) ]

let lower_options ctx =
  (* The unavailable options retain their slots, keeping the centered
     dialog and the format tabs in place while a preview is generated. *)
  overlay ~alignment:`top_leading
    [ options_rows ctx
    ; if_ ~test:(reactive (fun st -> st.S.fmt = S.Png) (st_sig ctx))
        (row ~key:"png-opts" ~cross:`center ~gap:16
           [ text ~key:"png-tb-l" ~value:(I18n.t "export/transparent-background") []
           ; checkbox ctx ~key:"cb-tb"
               ~show:(fun _ -> true)
               ~on:(fun st -> st.S.png_transparent)
               ~on_toggle:(fun () -> P.set_png_transparent (S.st ctx)) () ]) ]

let body (_ms : Model.t Signal.signal) : t =
  Lui_elements.scoped (fun ctx ->
    Signal.on_dispose ctx.ui_scope S.dispose_preview;
    S.open_ ctx;
    P.regen (S.st ctx);
    (column ~key:"export-page" ~style_class:"export"
      [ (* cljs .export.-m-5 > .p-6 → net 4px inner offset *)
         column ~key:"export-inner" ~padding:4 ~gap:12
          [ row ~key:"export-tabs" ~gap:16
              ([ fmt_btn ctx "ft-text" (I18n.t "export/format-text") S.Text
               ; fmt_btn ctx "ft-opml" "OPML" S.Opml
               ; fmt_btn ctx "ft-html" "HTML" S.Html ]
               (* PNG snapshots one target through the host offscreen
                  pipeline — web keeps the tab hidden because html2canvas
                  cannot capture windowed-outliner content faithfully *)
               @ (if P.png_export_supported then
                    match ((S.cur (S.st ctx)).S.block_uuids, (S.cur (S.st ctx)).S.page_uuid) with
                    | [ _ ], None -> [ fmt_btn ctx "ft-png" "PNG" S.Png ]
                    | _ -> []
                  else if (S.cur (S.st ctx)).S.has_top_level then []
                  else [ fmt_btn ctx "ft-png" "PNG" S.Png ])
               @ (if P.pdf_export_supported then [ fmt_btn ctx "ft-pdf" "PDF" S.Pdf ] else [])
               @ [ fmt_btn ctx "ft-edn" "EDN" S.Edn ])
          ; reactive
              (fun fmt ->
                match fmt with
                | S.Png -> png_preview ctx
                | S.Pdf -> pdf_preview ctx
                | _ ->
                    (* readonly preview textarea — the kind has no
                       ~readonly prop; the displayed text is regenerated
                       from state on every change anyway *)
                    Ui_components.with_props [Ui_components.Prop.overflow `hidden]
                      (box ~height:384
                         [ textarea ~key:"export-preview" ~height:384
                             ~text:(reactive
                               (fun (st : S.t) -> Option.value ~default:"" st.content)
                               (st_sig ctx)) [] ]))
              (Logseq_el.own ctx
                 (Signal.map
                    (fun (st : S.t) -> st.fmt) (st_sig ctx)))
          ; lower_options ctx
          ; copy_save_row ctx ] ]))
