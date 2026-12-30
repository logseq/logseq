(* Native math is typeset offline through embedded QuickJS + KaTeX and
   painted by the host image pipeline. Raw source remains the fail-fast
   fallback when a formula cannot be laid out. *)
let identifier = "logseq-katex"

let schema =
  Lui_extension.component identifier
    (Logseq_el.web_profile :: Logseq_el.native_profiles) false []
    [ Lui_extension.property "tex" Lui_extension.StringScalar true None
    ; Lui_extension.property "display" Lui_extension.BoolScalar false None
    ; Lui_extension.property "inline" Lui_extension.BoolScalar false None
    ; Lui_extension.property "style-class" Lui_extension.StringScalar false None
    ; Lui_extension.property "accessibility-identifier"
        Lui_extension.StringScalar false None
    ] []

let register registry = Lui_extension.register_component registry schema

let source_of_element (el : Ui_services.el) =
  Option.map (fun (resource : Native_katex.resource) -> resource.tex, resource.display)
    (Option.bind (el.attr "src") Native_katex.resource_of_url)

let fallback ?key ?foreground ~block ~tex () =
  if block then
      let lines = String.split_on_char '\n' tex in
      Lui_elements.column ?key ?foreground ~style_class:"latex"
        (List.map
           (fun line ->
             let value = if line = "" then " " else line in
             Lui_elements.text ~white_space:`pre_wrap ~value [])
           lines)
  else Lui_elements.text ?key ?foreground ~style_class:"latex-inline" ~value:tex []

let source_attr = "data-math-source"

let el ?key ?(display_row = false) ?(source_formula = false) ?color ?font_size ~block ~display ~tex () : Lui_elements.t =
 Lui_elements.custom (fun context parent ->
  match Native_katex.layout ~tex ~display with
  | Ok layout when layout.Native_katex.items <> [] ->
      let width, height, _depth = Native_katex.logical_size ?font_size layout in
      let dark =
        match Platform.theme_mode () with
        | "system" -> Host.prefers_dark ()
        | "dark" -> true
        | _ -> false
      in
      let image =
        let data_attrs =
          if block then [source_attr, "block"]
          else if source_formula then [source_attr, "inline"] else [] in
        Lui_elements.image ?key
          ~url:(Native_katex.resource_url ?ink:color ?font_size ~tex ~display ~dark ())
          ~width ~height ~alt:tex ~label:tex ~data_attrs []
      in
      let source =
        if block then
          Lui_elements.row ~grow:1. ~main:`center ~cross:`center
            ~margin_vertical:8 [ image ]
        else if display && display_row then
          Lui_elements.row ~container_relative_frame:`horizontal
            ~main:`center ~cross:`center ~margin_vertical:15 [ image ]
        else image
      in
      Lui_elements.mount context ?parent source
  | Error message when Str_util.contains message "KaTeX parse error:" ->
      Lui_elements.mount context ?parent
        (fallback ?key ~foreground:Ui_theme.Semantic.danger_text ~block ~tex ())
  | Ok _ | Error _ -> Lui_elements.mount context ?parent (fallback ?key ~block ~tex ()))
