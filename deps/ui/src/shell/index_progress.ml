open Lui_elements

(* cljs components/svg.cljs loader-fn — the ui/loading spinner
   (.lui-spinner default is size-5 = the old w-5 h-5 animate-spin svg) *)
let loader_svg : t = spinner ~key:"ldr" []

(* cljs header.cljs search-index-progress — renders while the worker
   reports its FTS index build for the current repo *)
let view (ms : Model.t Signal.signal) : t =
  reactive
    ~equal:(fun (a : Model.t) (b : Model.t) ->
      a.repo = b.repo && a.index_build = b.index_build)
    (fun (m : Model.t) ->
      let ib = m.Model.index_build in
      if
        (ib.ib_visible || ib.ib_running) && m.repo = Some ib.ib_repo
      then
        (* the progress kind emits the fill via --lui-progress-position;
           the __bar class keeps the chip's track sizing on web *)
        row ~key:"sip" ~cross:`center ~gap:8 ~corner_radius:4
          ~padding_horizontal:8 ~padding_vertical:4
          ~background:"var(--ls-tertiary-background-color)"
          ~accessibility_identifier:"search-index-progress" ~style_class:"search-index-progress"
          ~data_attrs:
            [ ("style", "opacity:0.9;-webkit-app-region:no-drag") ]
          [ box ~key:"sip-l"
              [ box ~key:"sip-i" ~style_class:"icon" [ loader_svg ] ]
          ; text ~key:"sip-t" ~white_space:`nowrap
              ~font_size:"0.75rem"
              ~style_class:"search-index-progress__text"
              ~value:
                (I18n.tf "search/index-progress"
                   [ string_of_int ib.ib_progress ])
              []
          ; progress ~key:"sip-b" ~width:64 ~height:4 ~corner_radius:4
              ~background:"var(--ls-quaternary-background-color)"
              ~style_class:"search-index-progress__bar"
              ~value:(Float.of_int ib.ib_progress /. 100.0)
              []
          ]
      else spacer ~key:"sip-none" [])
    ms
