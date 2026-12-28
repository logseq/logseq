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

let muted = "var(--lx-gray-11, var(--ls-primary-text-color))"

let checkbox ctx ~key ~on ~on_toggle text =
  Ui_components.checkbox ~key ~gap:8 ~min_width:0 ~min_height:24
    ~checked:(reactive on (st_sig ctx)) ~text:(I18n.t text)
    ~on_toggle:(fun _ -> on_toggle ()) []

let select_el ctx ~key ~label ~value ~options ~on_change =
  let st_sig = st_sig ctx in
  let open_st = Signal.state ctx.Lui_ui.ui_scheduler false in
  let label_of v =
    match List.assoc_opt v options with Some l -> l | None -> v
  in
  let close () =
    Signal.set open_st false;
    Runtime.flush ()
  in
  let label = I18n.t label in
  column ~key:(key ^ "-w") ~min_width:0 ~gap:5
       [ text ~value:label ~font_size:"13px" ~foreground:muted []
       ; select ~key ~label ~min_width:0 ~height:32
           ~text:(reactive (fun st -> label_of (value st)) st_sig)
           ~on_press:(fun _ ->
             Signal.set open_st (not (Runtime.signal_get open_st));
             Runtime.flush ())
           []
       ; reactive (fun open_ ->
             if open_ then
               Ui_components.menu_card ~key:(key ^ "-m") ~anchor:`above ~max_height:248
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
       ]

let indent_select ctx =
  select_el ctx ~key:"export-indent" ~label:"export/indent-style-label"
    ~value:(fun st -> st.S.indent_style)
    ~options:
      [ ("dashes", I18n.t "export/indent-style-dashes")
      ; ("spaces", I18n.t "export/indent-style-spaces")
      ; ("no-indent", I18n.t "export/indent-style-none") ]
    ~on_change:(fun v ->
      let st = S.st ctx in
      P.opt_change st (fun s -> { s with indent_style = v }))

let level_select ctx =
  select_el ctx ~key:"export-level" ~label:"export/level-lte"
    ~value:(fun st ->
      match st.S.level_lte with None -> "all" | Some n -> string_of_int n)
    ~options:
      (("all", I18n.t "export/all-levels")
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

let formats (s : S.t) =
  [ S.Text, I18n.t "export/format-text"; S.Opml, "OPML"; S.Html, "HTML" ]
  @ (match s.block_uuids, s.page_uuid with
     | [_], None when P.png_export_supported -> [S.Png, "PNG"]
     | _ -> [])
  @ (if P.pdf_export_supported then [S.Pdf, "PDF"] else [])
  @ [S.Edn, "EDN"]

let format_buttons ctx state =
  let items = formats state in
  let button (fmt, label) =
    let selected (s : S.t) = s.fmt = fmt in
    Ui_components.button ~variant:`ghost ~size:`sm ~text:label
      ~height:30 ~min_width:0 ~padding_horizontal:2 ~corner_radius:5
      ~selected:(reactive selected (st_sig ctx))
      ~background:(reactive (fun s -> if selected s then "hsl(var(--background))"
        else "transparent") (st_sig ctx))
      ~foreground:(reactive (fun s -> if selected s then "var(--lx-gray-12, hsl(var(--foreground)))"
        else muted) (st_sig ctx))
      ~on_press:(fun () -> P.set_fmt (S.st ctx) fmt) [] in
  grid ~key:"export-tabs" ~columns:(List.length items) ~min_width:0
    ~background:"var(--lx-gray-03, hsl(var(--muted)))" ~corner_radius:8
    ~padding:3 ~gap:2 (List.map button items)

let copy_save_row ctx =
  let unavailable (st : S.t) = match st.fmt with
    | S.Png -> st.png = None && not st.png_ready
    | S.Pdf -> st.pdf_status <> S.Pdf_ready
    | _ -> (match st.content with Some c -> String.trim c = "" | None -> true) in
  row ~key:"export-btns" ~gap:8 ~main:`end_ ~style_class:"export-btns"
    [ if_ ~test:(reactive (fun st -> st.S.fmt <> S.Pdf) (st_sig ctx))
        (Ui_components.button ~key:"export-copy" ~variant:`outline ~size:`sm ~height:34
           ~icon:(reactive (fun st -> if st.S.copied then `app "check" else `app "copy") (st_sig ctx))
           ~disabled:(reactive unavailable (st_sig ctx))
           ~on_press:(fun () ->
             let st = S.st ctx in
             if (S.cur st).fmt = S.Png then P.copy_png st else P.copy st)
           ~text:(reactive (fun st -> if st.S.copied then I18n.t "export/copied-to-clipboard"
             else I18n.t "ui/copy") (st_sig ctx)) [])
    ; Ui_components.button ~key:"export-save" ~variant:`primary ~size:`sm ~height:34
        ~icon:(`app "download") ~disabled:(reactive unavailable (st_sig ctx))
        ~text:(I18n.t "export/save-to-file")
        ~on_press:(fun () -> P.save_to_file (S.st ctx)) [] ]

let options_rows ctx width =
  let removal_option key name label =
    checkbox ctx ~key ~on:(fun st -> removal st name)
      ~on_toggle:(fun () -> toggle_removal ctx name) label in
  let text_only element = if_ ~test:(reactive in_text (st_sig ctx)) element in
  column ~key:"export-opts" ~style_class:"export-opts" ~gap:10 ~min_width:0
    [ Ui_parts.int_prop Lui_protocol.GridColumns
        ~value:(reactive (fun s -> if in_text s then 2 else 1) (st_sig ctx))
        (grid ~gap:12 [ text_only (indent_select ctx); level_select ctx ])
    ; Ui_parts.int_prop Lui_protocol.GridColumns
        ~value:(reactive (fun w -> if w < 560. then 1 else 2) width)
        (grid ~gap:6 ~min_width:0
           [ removal_option "cb-page-ref" "page-ref" "export/page-ref-text"
           ; removal_option "cb-emphasis" "emphasis" "export/remove-emphasis"
           ; removal_option "cb-tag" "tag" "export/remove-tags"
           ; checkbox ctx ~key:"cb-open" ~on:(fun st -> st.S.open_blocks_only)
               ~on_toggle:(fun () -> P.opt_change (S.st ctx) (fun s ->
                 { s with open_blocks_only = not s.open_blocks_only })) "export/open-blocks-only"
           ; text_only (removal_option "cb-property" "property" "export/remove-properties")
           ; text_only (checkbox ctx ~key:"cb-newline" ~on:(fun st -> st.S.newline_after_block)
               ~on_toggle:(fun () -> P.opt_change (S.st ctx) (fun s ->
                 { s with newline_after_block = not s.newline_after_block })) "export/newline-after-block") ]) ]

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

let body (_ms : Model.t Signal.signal) : t =
  Lui_elements.scoped (fun ctx ->
    Signal.on_dispose ctx.ui_scope S.dispose_preview;
    S.open_ ctx;
    let st = S.st ctx in
    P.regen st;
    let state = S.cur st in
    let title = match state.page_uuid, state.block_uuids with
      | Some _, _ -> I18n.t "export/page"
      | None, [_] -> I18n.t "export/block"
      | _ -> I18n.t "export/blocks" in
    let width = Ui_services.viewport_width_signal ~scheduler:ctx.ui_scheduler ~scope:ctx.ui_scope in
    let height = Ui_services.viewport_height_signal ~scheduler:ctx.ui_scheduler ~scope:ctx.ui_scope in
    let preview_height w h (s : S.t) =
      let options = match s.fmt with
        | S.Text -> if w < 560. then 260 else 170
        | S.Html | S.Opml -> if w < 560. then 200 else 140
        | _ -> 0 in
      max 100 (min 460 (int_of_float (h *. 0.88) - 200) - options) in
    column ~key:"export-page" ~style_class:"export" ~min_width:0 ~gap:14
      [ heading ~level:`h2 ~value:title ~font_size:"18px" ~font_weight:600
          ~line_height:"24px" ~margin:0 ~accessibility_identifier:"ls-dialog-title-export-page" []
      ; format_buttons ctx state
      ; if_ ~test:(reactive (fun s -> s.S.fmt <> S.Pdf && s.fmt <> S.Png) (st_sig ctx))
          (Ui_parts.int_prop Lui_protocol.HeightValue
             ~value:(reactive preview_height width height (st_sig ctx))
           (textarea ~key:"export-preview" ~min_width:0 ~padding:12 ~read_only:true
             ~label:(I18n.t "export/preview-alt") ~corner_radius:8
             ~text:(reactive (fun s -> Option.value ~default:"" s.S.content) (st_sig ctx)) []))
      ; if_ ~test:(reactive in_structured (st_sig ctx)) (options_rows ctx width)
      ; if_ ~test:(reactive (fun s -> s.S.fmt = S.Png) (st_sig ctx))
          (column ~gap:10 [png_preview ctx;
             checkbox ctx ~key:"cb-tb" ~on:(fun s -> s.S.png_transparent)
               ~on_toggle:(fun () -> P.set_png_transparent st) "export/transparent-background"])
      ; if_ ~test:(reactive (fun s -> s.S.fmt = S.Pdf) (st_sig ctx)) (pdf_preview ctx)
      ; copy_save_row ctx ])
