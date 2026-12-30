(* Rich block-title rendering — markdown-ish inline markup -> DOM elements.

   Public contract (do not change signatures; other areas call these):

     title : string -> Lui_elements.t list
       Render a raw block title string ("has a [[page]] and #tag") into
       elements to mount inside .block-content. Inline titles use a
       .block-title-wrap (span, or h1..h6 for headings). A multiline
       native heading groups that wrapper with its body continuation.
       Block-level constructs can emit separate elements.

   DOM contract: docs/e2e-contract.md §3.1 "Rich content".
   Inline markup lives in render_inline.ml; shared element helpers in
   render_dom.ml. *)

open Lui_elements
module D = Logseq_el

(* .block-title-wrap with inline-parsed children; plain titles become a
   direct text node (cljs parity — Playwright :text-is needs it).

   The key flips between "t" (text prop) and "c" (children) so a
   text↔children transition remounts: LUI applies the textContent write
   before the child removal within a batch, which would detach the
   tracked child early. *)
(* non-span tag is always h1..h6 (callers pass ~tag:("h" ^ lvl)) *)
let h_element_tag tag =
  match tag with
  | "h1" -> (`h1, `H1)
  | "h2" -> (`h2, `H2)
  | "h3" -> (`h3, `H3)
  | "h4" -> (`h4, `H4)
  | "h5" -> (`h5, `H5)
  | "h6" -> (`h6, `H6)
  | _ -> invalid_arg ("wrap: not a heading tag: " ^ tag)


(* Browser heading typography currently comes from stylesheet rules that
   style-less hosts cannot consume. Keep the same values as typed props so
   headings have master's size/weight on every backend. *)
let heading_font_size tag =
  match tag with
  | "h1" -> "2rem"
  | "h2" -> "1.5rem"
  | "h3" -> "1.2rem"
  | "h4" -> "1rem"
  | "h5" -> "0.83rem"
  | "h6" -> "0.75rem"
  | _ -> invalid_arg ("wrap: not a heading tag: " ^ tag)

(* Web draws the h1/h2 rule as border-bottom from the stylesheet. Native
   cannot consume that rule, so use the same inset-shadow hairline idiom
   as the other shared one-pixel separators. The raw web twin does not
   lower `shadow`; typed standard headings therefore opt in only on
   native hosts below to avoid double-painting the web border. *)
let heading_rule_shadow =
  "inset 0 -1px 0 0 var(--lx-gray-06, var(--ls-quaternary-background-color, var(--rx-gray-06)))"

let heading_has_rule tag = tag = "h1" || tag = "h2"
let heading_top_margin tag = if heading_has_rule tag then 4 else 0

(* Compact block headings keep a full 24px box even when the line is shorter. *)
let compact_heading_min_height = 24

let heading_line_height tag =
  if heading_has_rule tag then "1.38em"
  else Printf.sprintf "%dpx" compact_heading_min_height

let heading_rule_bottom_padding () =
  (* Reserve the layout space of Web's 1px border when painting an inset rule. *)
  if Ui_services.env_native_block_controls () then 5 else 4

let heading_font_size_px tag =
  match tag with
  | "h1" -> 32.
  | "h2" -> 24.
  | "h3" -> 19.2
  | "h4" -> 16.
  | "h5" -> 13.28
  | "h6" -> 12.
  | _ -> invalid_arg ("wrap: not a heading tag: " ^ tag)

let heading_line_height_px tag =
  if heading_has_rule tag then heading_font_size_px tag *. 1.38
  else Float.of_int compact_heading_min_height

let heading_first_line_height tag =
  Float.round (heading_line_height_px tag) |> Int.of_float

let heading_ext_props tag =
  let size = heading_font_size_px tag in
  let line_height = heading_line_height_px tag in
  [ ("font-size", Lui_protocol.FloatValue size)
  ; ("font-weight", Lui_protocol.IntValue 600)
  ; ("line-height", Lui_protocol.FloatValue line_height)
  ; ("orientation", Lui_protocol.StringValue "horizontal")
  ; ("cross", Lui_protocol.StringValue "center")
  ; ("flex-wrap", Lui_protocol.StringValue "wrap") ]
  @ if heading_has_rule tag then
      [ ("margin-top", Lui_protocol.StringValue (string_of_int (heading_top_margin tag)))
      ; ("margin-bottom", Lui_protocol.StringValue "8")
      ; ("padding-bottom", Lui_protocol.StringValue
           (string_of_int (heading_rule_bottom_padding ())))
      ; ("grow", Lui_protocol.FloatValue 1.)
      ; ("shadow", Lui_protocol.StringValue heading_rule_shadow) ]
    else [ ("min-height", Lui_protocol.StringValue
              (Printf.sprintf "%dpx" compact_heading_min_height)) ]

let heading_typography_props tag =
  let font_size = heading_font_size tag in
  [ Ui_components.Prop.font_size font_size
  ; Ui_components.Prop.font_weight 600
  ; Ui_components.Prop.line_height (heading_line_height tag)
  ; Ui_components.Prop.margin_top (heading_top_margin tag)
  ; Ui_components.Prop.margin_bottom (if heading_has_rule tag then 8 else 0)
  ; Ui_components.Prop.padding_bottom
      (if heading_has_rule tag then heading_rule_bottom_padding () else 0) ]
  @ if not (heading_has_rule tag) then
      [ Ui_components.Prop.min_height compact_heading_min_height ]
    else if Ui_services.env_native_block_controls () then
      [ Ui_components.Prop.grow 1.; Ui_components.Prop.shadow heading_rule_shadow ]
    else []

let wrap ?(cls = "block-title-wrap") ?(tag = "span") ?(self = "")
    ?(video_macros = [])
    ?(wrap_attrs = []) ?(prefix : t option = None) ?(source_offsets = false) ?(asset_context = Render_inline.Preview)
    ?query_function ?highlight ?parsed s : t =
  let plain_text s =
    match highlight, parsed with
    | None, None ->
        (* The native text shaper preserves hard breaks within a text value.
           Separate inline children are laid out next to one another. *)
        let allow_newlines =
          Platform.desktop && tag = "span" && Option.is_none prefix
          && not (Str_util.long_multiline s)
        in
        Render_inline.plain_text ~allow_newlines s
    | _ -> None
  in
  let inline_children display_math_row ~hard_breaks =
    match parsed with
    | Some children -> children
    | None ->
        Render_inline.parse ~self ?query_function ~display_math_row ~hard_breaks ~source_offsets ~asset_context ?highlight s
  in
  if tag = "div" then
    (* cljs uses div.block-title-wrap.has-video-embed for video titles —
       video-inline-segments-cp wraps leading text in .video-inline-text
       and each video macro in .video-embed-block *)
    let occurrences = Hashtbl.create 4 in
    let add_text start stop children =
      let before = Render_inline.sub s start (stop - start) in
      if String.trim before = "" then children
      else
        D.el ~tag:"div" ~style_class:"video-inline-text"
          (Render_inline.parse ~self ?query_function ~display_math_row:`Outline_width
             ~asset_context:(Render_inline.nested_asset_context asset_context) ?highlight before)
          :: children
    in
    let rec segments start children = function
      | [] -> List.rev (add_text start (String.length s) children)
      | (macro : Render_inline.video_macro) :: rest ->
          let occurrence_key =
            (macro.name, List.nth_opt macro.arguments 0)
          in
          let occurrence =
            Option.value (Hashtbl.find_opt occurrences occurrence_key) ~default:0
          in
          Hashtbl.replace occurrences occurrence_key (occurrence + 1);
          let children = add_text start macro.start children in
          let embed = Render_inline.macro_el ~refs:[] ~self
              ~video_occurrence:occurrence macro.body in
          segments macro.stop (embed :: children) rest
    in
    let children = segments 0 [] video_macros in
    D.el ~key:("btw-d-" ^ tag) ~tag ~style_class:cls ~attrs:wrap_attrs
      ((match prefix with Some p -> [ p ] | None -> []) @ children)
  else if tag <> "span" then
    (* h1..h6.block-title-wrap are e2e contract *)
    match plain_text s, prefix with
    | Some text, None ->
        let level, as_tag = h_element_tag tag in
        Ui_components.with_props (heading_typography_props tag)
          (heading ~key:("btw-t-" ^ tag) ~level ~as_:as_tag ~style_class:cls
             ~data_attrs:wrap_attrs ~value:text [])
    | Some text, Some p ->
        (* annotation blocks carry plain hl text — prefix-link sibling +
           raw text node (cljs puts the title children after .prefix-link).
           TODO(component): hN-with-children needs the heading kind to
           accept children (heading is a leaf; text ~as_ only covers
           phrasing tags) *)
        D.el ~key:("btw-a-" ^ tag) ~tag ~style_class:cls ~attrs:wrap_attrs
          ~ext_props:(heading_ext_props tag)
          [ p; D.txt text ]
    | None, _ ->
        (* TODO(component): same heading-children gap as btw-a *)
        D.el ~key:("btw-c-" ^ tag) ~tag ~style_class:cls ~attrs:wrap_attrs
          ~ext_props:(heading_ext_props tag)
          ((match prefix with Some p -> [ p ] | None -> [])
           @ inline_children `Outline_width ~hard_breaks:false)
  else
    match plain_text s, prefix with
    | Some v, None ->
        text ~key:("btw-t-" ^ tag) ~style_class:cls ~value:v []
    | Some v, Some p ->
        (* logseq-span, not text: prefix/title children must render on
           every backend, and text is a leaf on hosts that drop a text
           node's children (native) or reject extension children inside
           it *)
        D.el ~key:("btw-a-" ^ tag) ~tag ~style_class:cls ~attrs:wrap_attrs
          [ p; D.txt v ]
    | None, _ ->
        (* same: the mixed run may carry logseq-* children (emoji,
           katex slots) which a standard text node cannot admit *)
        Render_inline.title_span ~key:("btw-c-" ^ tag) ~style_class:cls ~attrs:wrap_attrs
          ((match prefix with Some p -> [ p ] | None -> [])
           @ inline_children `Text_width ~hard_breaks:(Option.is_none prefix))

(* #..###### markdown heading at title start *)
let heading_level s =
  let n = String.length s in
  let rec count i =
    if i < n && s.[i] = '#' then count (i + 1) else i
  in
  let i = count 0 in
  if i >= 1 && i <= 6 && i < n && (s.[i] = ' ' || s.[i] = '\t')
  then Some (i, String.trim (String.sub s (i + 1) (n - i - 1)))
  else None


(* #+BEGIN_QUOTE is deprecated in db graphs — cljs renders a
   .warning notice (t :block/deprecated-quote), not a quote block *)
let deprecated_quote s = Str_util.starts_with_ci s "#+begin_quote"

(* #+BEGIN_QUERY — same deprecation treatment (cljs
   :block/deprecated-query-syntax) *)
let deprecated_query s = Str_util.starts_with_ci s "#+begin_query"

(* '#+BEGIN_EXPORT latex' — deprecated in favor of '/Math block' *)
let deprecated_latex_export s =
  Str_util.starts_with_ci s "#+begin_export"
  && Str_util.starts_with_ci
       (String.trim
          (String.sub s (String.length "#+begin_export")
             (String.length s - String.length "#+begin_export")))
       "latex"

let deprecated_warning key =
  box ~style_class:"warning" [ text ~value:(I18n.t key) [] ]

let src_block_with_save = Str_util.src_block_with_save

let src_block s =
  match src_block_with_save s with
  | Some (lang, body, _, _) -> Some (lang, body)
  | None -> None

(* blocks tagged logseq.class/Query (created by the /query commands)
   render the outer .custom-query-results + .ls-query-setting shell;
   the query source lives on the hidden logseq.property/query value
   block and the queries area fills in real results later. *)
let line_wrap_override_slot : bool option Signal.state_slot =
  Signal.state_slot "code-line-wrap-override"

(* cljs components/block.cljs src-cp actions bar — .code-block-actions
   with a language picker button + copy button. Handlers live in
   Code_mirror (open_lang_picker/copy_button). *)
let code_block_actions ~self ~instance_key ~calc lang =
 Lui_elements.scoped (fun outer_context ->
  let context =
    Lui_ui.child_context outer_context ("code-actions:" ^ instance_key)
  in
  let wrap_override =
    Signal.state_at context.Lui_ui.ui_scheduler context.Lui_ui.ui_state_scope
      line_wrap_override_slot None
  in
  (* the language picker is anchored by the .select-language query in
     Code_mirror — the class stays *)
  let effective_wrap override_value model =
    match override_value with
    | Some value -> value
    | None -> Code_mirror.configured_line_wrapping_in_model model ~lang
  in
  let wrap_button =
    if calc || self = "" then Logseq_el.fragment []
    else
      Ui_components.icon_button ~key:"wrap" ~variant:`ghost ~size:`sm
        ~width:28 ~height:28 ~padding:0
        ~accessibility_identifier:("code-line-wrap-" ^ self)
        ~label:(I18n.t "editor/toggle-line-wrapping")
        ~tooltip:(I18n.t "editor/toggle-line-wrapping")
        ~icon:(`app "text-wrap")
        ~selected_signal:
          (reactive effective_wrap
             (Signal.value wrap_override) (Runtime.model_signal ()))
        ~background_signal:
          (reactive
             (fun override_value model ->
                if effective_wrap override_value model then
                  "var(--lx-accent-04-alpha, var(--ls-secondary-background-color))"
                else "transparent")
             (Signal.value wrap_override) (Runtime.model_signal ()))
        ~foreground_signal:
          (reactive
             (fun override_value model ->
                if effective_wrap override_value model then
                  "var(--lx-accent-11, var(--ls-link-text-color))"
                else "var(--ls-secondary-text-color)")
             (Signal.value wrap_override) (Runtime.model_signal ()))
        ~on_press:(fun _ ->
          let model = Runtime.model () in
          let default = Code_mirror.configured_line_wrapping_in_model model ~lang in
          let current =
            Option.value (Runtime.signal_get wrap_override) ~default
          in
          let next = not current in
          Runtime.signal_set wrap_override
            (if next = default then None else Some next);
          Code_mirror.set_line_wrap_override instance_key next)
        []
  in
  row ~key:"cba" ~style_class:"code-block-actions" ~gap:4
    ~transition:"opacity 300ms ease-in"
    [ (if Ui_services.env_publishing () then text ~value:lang [] else Ui_components.button ~key:"sl" ~variant:`ghost ~size:`sm
        ~style_class:"select-language"
        ~accessibility_identifier:("code-language-" ^ self)
        ~text:
          (if lang <> "" then Code_mirror.language_label lang
           else I18n.t "editor/code-language-placeholder")
        ~icon:(`app "chevron-down") ~icon_placement:`trailing
        ~on_press:(fun _ -> Code_mirror.open_lang_picker self)
        [])
    ; wrap_button
    ; Ui_components.button ~key:"cp" ~variant:`ghost ~size:`sm
        ~icon:(`app "copy") ~icon_placement:`leading
        ~text:(I18n.t "ui/copy")
        ~on_press:(fun _ -> Code_mirror.copy_button ~instance_key)
        []
    ])

(* cljs src-cp + extensions/code.cljs editor DOM:
   .ui-fenced-code-editor > .ls-code-editor-wrap > (.code-block-actions +
   .extensions__code > .extensions__code-lang? + .code-editor >
   logseq-codemirror > textarea + calc-results?). The extension adapter
   emits the textarea and mounts the real CodeMirror on it (vendored
   codemirror@5) —
   DOM structure matches cljs so both display and edit look identical.
   ~extra appends inside .extensions__code (the src-eval .results div). *)
let code_block ?(self = "") ?(extra = []) ?(editable = true)
    ?(save_source = Fun.id) lang code = Lui_elements.scoped (fun context ->
  let lang =
    (* cljs src-cp aliases the fence's stored lang to clojure *)
    match lang with
    | "edn" | "clj" | "cljc" | "cljs" | "clojurescript" -> "clojure"
    | l -> l
  in
  let native = Lui_ui.host context = Lui_protocol.GenericHost in
  Render_code.block ~self ~lang ~native ~editable ~extra ~source_role:"block"
    ~actions:(fun ~instance_key ~calc ->
      code_block_actions ~self ~instance_key ~calc lang)
    ~on_event:(fun ~name ~value ~key ->
      Code_mirror.on_native_event self ~name ~value:(Option.map save_source value) ~key)
    code)

let has_sub hay needle =
  let n = String.length hay and m = String.length needle in
  let rec go i =
    i + m <= n && (String.sub hay i m = needle || go (i + 1))
  in
  go 0

(* "#+BEGIN_SRC clojure :results" — cljs src-cp evals the body through
   sci/eval-string ('block bound) only for clojure language + :results
   option. Options only survive on raw #+BEGIN_SRC titles (saved
   display-type=code blocks drop the fence header). *)
let src_eval_parts s =
  match src_block_with_save s with
  | Some (hdr, code, save_source, _) -> (
      match String.index_opt hdr ' ' with
      | None -> None
      | Some i ->
          let lang = String.sub hdr 0 i in
          let opts = String.sub hdr (i + 1) (String.length hdr - i - 1) in
          if String.lowercase_ascii lang = "clojure"
             && has_sub opts ":results"
          then Some (lang, code, save_source)
          else None)
  | None -> None

(* async eval-string -> div > code "Results" + .results.mt-1 > pre.code;
   stays empty until the worker answers (cljs mounts the shell and fills
   the value when sci resolves) *)
let src_eval_el ~(code : string) ~(uuid : string) : t =
 Lui_elements.scoped (fun context ->
  let st = Signal.state context.Lui_ui.ui_scheduler "" in
  Render_state.with_repo (fun repo ->
      Runtime.invoke3 "thread-api/eval-string" (Wire.String repo)
        (Wire.String code) (Wire.String uuid)
      |> Js.Promise.then_ (fun w ->
             (match w with
              | Wire.String s -> Runtime.signal_set st s
              | Wire.Nil -> ()
              | w -> Runtime.signal_set st (Edn.to_string w));
             Js.Promise.resolve ())
      |> ignore);
  (box
     [ (* <code>/<pre> carry element-tag semantics (:not(pre) > code
          styling, pre whitespace); the result text itself rides a
          signal prop *)
       text ~key:"rsc" ~as_:`Code ~value:(I18n.t "view/results") []
     ; box ~margin_top:4
         [ text ~key:"rsp" ~as_:`Pre ~style_class:"code"
             ~value_signal:(Signal.value st)
             [] ] ]))

(* cljs cards-block?: logseq.class/Cards tag adds a "Practice" ghost
   button next to the title that opens the flashcards modal
   ([:modal/show-cards (:db/id block)] -> ls:open-cards {eid}) *)
let practice_button ~eid =
  row ~key:"pr" ~main:`start
    [ Ui_components.button ~variant:`ghost ~size:`sm ~padding_horizontal:4
        ~style:(Slot_style.typography ~font_size:"0.75rem" ())
        ~foreground:"hsl(var(--muted-foreground))"
        ~label:(I18n.t "block/practice-cards")
        ~tooltip:(I18n.t "block/practice-cards")
        ~text:(I18n.t "block/practice")
        ~on_press:(fun _ ->
          Ui_services.dom_dispatch_json "ls:open-cards"
            (match eid with
             | Some id -> Json.Object [ ("eid", Json.Number (Float.of_int id)) ]
             | None -> Json.Null))
        [] ]

let practice_el ~eid =
  Lui_elements.scoped (fun _ ->
    match !Runtime.model_source with
    | Some model ->
        if_ ~test:(reactive Model.flashcards_enabled model) (practice_button ~eid)
    | None ->
        if Model.flashcards_enabled (Runtime.model ()) then practice_button ~eid
        else spacer [])

let is_query_block (b : Model.block) =
  List.mem "logseq.class/Query" b.Model.block_tag_idents

let is_cards_block (b : Model.block) =
  List.mem "logseq.class/Cards" b.Model.block_tag_idents

(* cljs custom-query*: class-Query blocks render their live query inside
   .custom-query > .bd > .custom-query-results BELOW .block-main-container
   (a sibling inside .ls-block). Settings mount separately above the results. *)
let query_below_el ?page_title uuid =
  Ui_components.with_props [ Ui_components.Prop.padding_left 42 ] @@
  box ~key:("cq-" ^ uuid)
    [ box ~style_class:"bd"
        [ box ~style_class:"custom-query-results"
            [ Views_view.query_view ?page_title uuid ]
        ]
    ]

(* consecutive lines starting with '>' form a mldoc Quote — cljs
   [:blockquote.ls-blockquote (markup-elements-cp config l)] *)
let quote_surface ?key children =
  let open Ui_components in
  with_props
    [ Prop.position `relative
    ; Prop.padding_left 20; Prop.padding_right 16; Prop.padding_vertical 8
    ; Prop.background "var(--ls-page-blockquote-bg-color, var(--lx-gray-04))"
    ; Prop.foreground "var(--ls-page-blockquote-color)" ]
    (column ?key ~grow:1. ~min_width:0 ~margin_vertical:8
      (with_props
        [ Prop.position `absolute; Prop.inset_left 0.; Prop.inset_top 0.
        ; Prop.inset_bottom 0.; Prop.pointer_enabled false ]
        (box ~key:"quote-border" ~width:4
           ~background:"var(--ls-page-blockquote-border-color, var(--lx-gray-05-alpha, var(--ls-border-color)))"
           []) :: children))

let quote_line_body l =
  let l = String.trim l in
  let b = String.sub l 1 (String.length l - 1) in
  if String.length b > 0 && b.[0] = ' ' then
    String.sub b 1 (String.length b - 1)
  else b

let quote_el ~self lines : t =
  quote_surface
    [ D.el ~tag:"blockquote" ~style_class:"ls-blockquote"
        (Render_inline.parse ~self
           (String.concat "\n" (List.map quote_line_body lines))) ]

(* consecutive lines starting with '|' form a mldoc Table; a row of
   ---/: cells is a rule — a rule right after row 1 makes it the header
   (cljs table {:header :groups}), later rules split tbody groups *)
let table_cells line =
  let l = String.trim line in
  let n = String.length l in
  let b = if n > 0 && l.[0] = '|' then 1 else 0 in
  let e = if n - b > 0 && l.[n - 1] = '|' then n - 1 else n in
  List.map String.trim
    (String.split_on_char '|' (String.sub l b (e - b)))

let table_sep_row cells =
  cells <> []
  && List.for_all
       (fun c ->
         c <> ""
         && String.for_all
              (fun ch -> ch = '-' || ch = ':' || ch = ' ')
              c
         && String.contains c '-')
       cells

let markdown_table ~self ?query_function header groups : t =
  let wrapper_class =
    "table-wrapper classic-table force-visible-scrollbar markdown-table" in
  let parse = Render_inline.parse ~self ?query_function in
  Lui_elements.scoped (fun context ->
    if Lui_ui.host context = Lui_protocol.GenericHost then begin
      let rows = Option.to_list header @ List.concat groups in
      let count = List.fold_left (fun n cells -> max n (List.length cells)) 0 rows in
      (* Share the column sizes across all rows. Short token columns leave
         the remaining width to cells that need to wrap prose. *)
      let widths = Array.make count (Some 0) in
      List.iter (List.iteri (fun index cell ->
        widths.(index) <- Option.bind widths.(index) (fun longest ->
          if String.length cell <= 8 &&
             String.for_all (function
               | 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '_' | '-' | '.' -> true
               | _ -> false) cell
          then Some (max longest (String.length cell))
          else None))) rows;
      let row_el ~heading cells =
        let cells = Array.of_list cells in
        row ~cross:`stretch ~min_width:0
          (Array.to_list (Array.mapi (fun index width ->
             let cell = if index < Array.length cells then cells.(index) else "" in
             let width, grow, white_space = match width with
               | Some n -> (max 36 (14 + n * 9), 0., `nowrap)
               | None -> (0, 1., `normal) in
             column ~width ~grow ~shrink:0. ~min_width:0 ~padding:6
               ~border_width:1 ~border_color:"var(--ls-border-color)"
               ?background:(if heading then Some
                 "var(--lx-gray-03, var(--ls-tertiary-background-color))" else None)
               [paragraph ~style_class:"markdown-table-cell-text" ~margin:0
                  ~min_width:0 ~white_space (parse cell)])
             widths))
      in
      column ~style_class:wrapper_class ~container_relative_frame:`horizontal
        ~cross:`stretch ~min_width:0
        (Option.fold ~none:[] ~some:(fun cells -> [row_el ~heading:true cells]) header
         @ List.concat_map (List.map (row_el ~heading:false)) groups)
    end else
      let row_el tag cells =
        D.el ~tag:"tr" (List.map (fun cell ->
          D.el ~tag ~attrs:[("scope", "col")] (parse cell)) cells) in
      D.el ~tag:"div" ~style_class:wrapper_class
        [D.el ~tag:"table"
           ~attrs:[("border", "2"); ("cellspacing", "0"); ("cellpadding", "6");
                   ("rules", "groups"); ("frame", "hsides")]
           (Option.fold ~none:[] ~some:(fun cells ->
              [D.el ~tag:"thead" [row_el "th" cells]]) header
            @ List.map (fun group -> D.el ~tag:"tbody" (List.map (row_el "td") group)) groups)])

let table_el ~self lines : t =
  let rows = List.map table_cells lines in
  let header, body =
    match rows with
    | [ h; sep ] when table_sep_row sep -> (Some h, [])
    | h :: sep :: rest when table_sep_row sep -> (Some h, rest)
    | _ -> (None, rows)
  in
  let groups, cur =
    List.fold_left
      (fun (groups, cur) r ->
        if table_sep_row r then (List.rev cur :: groups, [])
        else (groups, r :: cur))
      ([], []) body
  in
  let groups = List.rev (List.rev cur :: groups) in
  markdown_table ~self header groups

(* split a multi-line title into mldoc-level segments — Quote (> ),
   Table (| ) and plain paragraphs — rendered as siblings like cljs
   markup-elements-cp *)
let block_els ~self ~wrap_attrs ~prefix s : t list =
  let kind_of l =
    let l = String.trim l in
    if String.starts_with ~prefix:"> " l then `Quote
    else if String.length l > 0 && l.[0] = '|' then `Table
    else `Para
  in
  let segs =
    let rec go segs cur_kind cur_ls = function
      | [] -> List.rev ((cur_kind, cur_ls) :: segs)
      | l :: rest ->
          let k = kind_of l in
          if k = cur_kind then go segs k (l :: cur_ls) rest
          else go ((cur_kind, cur_ls) :: segs) k [ l ] rest
    in
    match String.split_on_char '\n' s with
    | [] -> []
    | l :: rest -> go [] (kind_of l) [ l ] rest
  in
  (* prefix (annotation .prefix-link) attaches to the first segment's
     wrap, matching the cljs layout *)
  let used = ref false in
  let take_prefix () =
    if !used then None
    else (
      used := true;
      prefix)
  in
  List.map
    (fun (kind, ls) ->
      match kind with
      | `Quote -> quote_el ~self (List.rev ls)
      | `Table -> table_el ~self (List.rev ls)
      | `Para ->
          wrap ~self ~wrap_attrs ~prefix:(take_prefix ())
            (String.concat "\n" (List.rev ls)))
    segs

let heading_content ?heading s =
  (* Template copies can retain a Markdown prefix alongside the same
     heading property. Consume the marker once, as for a raw title. *)
  match heading, heading_level s with
  | Some lvl, Some (prefix, rest) when prefix = lvl -> (rest, Some lvl)
  | Some lvl, _ when lvl >= 1 && lvl <= 6 -> (s, Some lvl)
  | _, Some (lvl, rest) -> (rest, Some lvl)
  | _, None -> (s, None)

(* content for a (possibly quoted) body — headings nest inside quote *)
let content ?(heading : int option) ?(self = "") ?query_function ?(wrap_attrs = [])
    ?(prefix : t option = None) ?(source_offsets = false) ?(asset_context = Render_inline.Preview) ?highlight s =
  let rest, lvl = heading_content ?heading s in
  let video_macros = Render_inline.video_macros rest in
  if video_macros <> [] then
    (* cljs: video titles render div.block-title-wrap.has-video-embed
       (.as-heading keeps the heading styling); segments wrap each
       video macro in .video-embed-block *)
    wrap ~tag:"div"
      ~cls:
        ("block-title-wrap has-video-embed"
         ^ match lvl with Some _ -> " as-heading" | None -> "")
      ~self ?query_function ~wrap_attrs ~prefix ~video_macros ~asset_context ?highlight rest
  else
    match lvl with
    | Some lvl ->
        let heading_line =
          wrap ~tag:("h" ^ string_of_int lvl)
            ~cls:"block-title-wrap as-heading" ~asset_context ~self ?query_function ~wrap_attrs ~prefix
            ?highlight
        in
        (match String.index_opt rest '\n' with
         | None -> heading_line rest
         | Some i ->
             (* Master renders the text after the first break as block body. *)
             let with_body heading body =
               column ~grow:1. ~min_width:0 ~cross:`stretch [ heading; body ]
             in
             if Option.is_none highlight &&
                Option.is_some (Render_inline.plain_text ~allow_newlines:true rest)
             then
               let body = String.sub rest (i + 1) (String.length rest - i - 1) in
               with_body (heading_line (String.sub rest 0 i))
                 (wrap ~cls:"block-body" ~self ?query_function ?highlight body)
             else
               let first, body = Render_inline.heading_lines ~asset_context ~self ?query_function ?highlight rest in
               let heading = heading_line ~parsed:first "" in
               match body with
               | None -> heading
               | Some body -> with_body heading (wrap ~cls:"block-body" ~parsed:body ""))
    | None ->
        if rest = "" then
          D.el ~key:"btw-empty" ~tag:"span"
            ~style_class:"block-title-wrap" ~attrs:wrap_attrs
            ((match prefix with Some p -> [ p ] | None -> [])
             @ [ text ~key:"btw-empty-line" ~value:{js|​|js} [] ])
        else wrap ~self ?query_function ~wrap_attrs ~prefix ~source_offsets ~asset_context ?highlight rest


(* @@html:<fragment> whole-title — parsed into real elements so the e2e
   can address the emitted markup (#embed-test). *)
let html_body s =
  let t = String.trim s in
  if Str_util.starts_with_ci t "@@html:" then
    Some (String.trim (String.sub t 7 (String.length t - 7)))
  else None

(* -- block-body constructs (cljs mldoc emits .block-body siblings of
   .block-content-inner for titles that carry non-inline content) -- *)

(* "> body" blockquote — cljs markup renders
   blockquote.ls-blockquote > .is-paragraph > content + <br> *)
let quote_body s =
  if String.starts_with ~prefix:"> " s then
    let strip_marker l =
      let l =
        if String.length l > 0 && l.[0] = '>' then
          String.sub l 1 (String.length l - 1)
        else l
      in
      if String.length l > 0 && l.[0] = ' ' then
        String.sub l 1 (String.length l - 1)
      else l
    in
    (* mldoc Quote semantics: the '>' marker is stripped from every
       continuation line, not just the first — lazy continuation lines
       without a marker keep their text *)
    let lines = String.split_on_char '\n' s in
    let stripped =
      String.concat "\n" (List.map strip_marker lines)
    in
    Some (String.trim stripped)
  else None

let quote_el ~asset_context ~self ?query_function body : t =
  D.el ~key:("qbody-" ^ self) ~tag:"div" ~style_class:"block-body"
    [ quote_surface
      [ D.el ~tag:"blockquote" ~style_class:"ls-blockquote"
        [ D.el ~tag:"div" ~style_class:"is-paragraph"
            (Render_inline.parse ~self ?query_function ~display_math_row:`Text_width
               ~hard_breaks:true ~asset_context body @ [ text ~key:"q-newline" ~value:"\n" [] ]) ] ] ]

(* markdown pipe table — cljs markup renders
   .table-wrapper.classic-table.force-visible-scrollbar.markdown-table >
   table.table-auto > colgroup + thead + tbody, all cells .org-left *)
let table_parts s =
  let lines = String.split_on_char '\n' s in
  let is_sep l =
    String.length l > 0 && l.[0] = '|'
    && String.exists (fun c -> c = '-') l
    && String.for_all
         (fun c -> c = '-' || c = '|' || c = ':' || c = ' ')
         l
  in
  let cells source_line =
    let line = String.trim source_line in
    let length = String.length line in
    let first = if length > 0 && line.[0] = '|' then 1 else 0 in
    let stop =
      if length > first && line.[length - 1] = '|' then length - 1
      else length
    in
    let output = Buffer.create length in
    let rec scan i acc =
      if i >= stop then
        List.rev (String.trim (Buffer.contents output) :: acc)
      else if line.[i] = '\\' && i + 1 < stop && line.[i + 1] = '|' then (
        Buffer.add_char output '|';
        scan (i + 2) acc)
      else if line.[i] = '|' then (
        let acc = String.trim (Buffer.contents output) :: acc in
        Buffer.clear output;
        scan (i + 1) acc)
      else (
        Buffer.add_char output line.[i];
        scan (i + 1) acc)
    in
    scan first []
  in
  match lines with
  | l0 :: l1 :: rest
    when String.length l0 > 0 && l0.[0] = '|' && is_sep l1
         && List.for_all
              (fun l -> String.length l > 0 && l.[0] = '|')
              rest ->
      Some (cells l0, List.map cells rest)
  | _ -> None

let table_el ~self ?query_function (header, rows) : t =
  column ~key:("tbody-" ^ self) ~style_class:"block-body"
    ~grow:1. ~min_width:0 ~cross:`stretch
    [markdown_table ~self ?query_function (Some header) [rows]]

let horizontal_rule s =
  let s = String.trim s in
  let length = String.length s in
  if length < 3 || not (List.mem s.[0] ['-'; '*'; '_']) then false
  else
    let rec scan i count =
      if i = length then count >= 3
      else if s.[i] = s.[0] then scan (i + 1) (count + 1)
      else if s.[i] = ' ' || s.[i] = '\t' then scan (i + 1) count
      else false
    in
    scan 0 0

let rule_el ~self : t =
 Lui_elements.scoped (fun ctx ->
  let viewport = Ui_services.viewport_width_signal
    ~scheduler:ctx.Lui_ui.ui_scheduler ~scope:ctx.Lui_ui.ui_scope in
  (Ui_parts.int_prop Lui_protocol.MarginTop
     ~value:(reactive (fun width -> if width >= 640. then 32 else 16) viewport)
   (Ui_parts.int_prop Lui_protocol.MarginBottom
     ~value:(reactive (fun width -> if width >= 640. then 32 else 16) viewport)
   (divider ~key:("rule-" ^ self)
     ~margin_horizontal:0
     ~height:1 ~border_width:0
     ~background:"var(--lx-gray-05, var(--ls-border-color, var(--rx-gray-05)))" []))))

(* Keep the marker position in the original title. Equal labels, formatting and
   references must not affect which checkbox is toggled. *)
let checklist s =
  let n = String.length s in
  let rec indent i = if i < n && (s.[i] = ' ' || s.[i] = '\t') then indent (i + 1) else i in
  let paragraph start stop acc =
    if start >= stop then acc
    else `Paragraph (Render_inline.sub s start (stop - start)) :: acc
  in
  let rec scan start i acc =
    if i >= n then
      match acc with [] -> None | _ -> Some (List.rev (paragraph start n acc))
    else match Str_util.source_fence_at s i with
    | Some fence -> scan start fence.stop acc
    | None ->
        let stop = Option.value (String.index_from_opt s i '\n') ~default:n in
        let first = indent i in
        let mark = indent (first + 1) in
        if first + 1 < mark && mark + 3 <= stop && List.mem s.[first] ['-'; '*'; '+']
           && s.[mark] = '[' && List.mem s.[mark + 1] [' '; 'x'; 'X'] && s.[mark + 2] = ']'
           && (mark + 3 = stop || s.[mark + 3] = ' ' || s.[mark + 3] = '\t')
        then
          let label = indent (mark + 3) in
          let item = `Item (mark + 1, s.[mark + 1] <> ' ', Render_inline.sub s label (stop - label)) in
          scan (stop + 1) (stop + 1) (item :: paragraph start (i - 1) acc)
        else scan start (stop + 1) acc
  in
  if String.contains s '[' && (String.contains s '\n' || List.mem s.[0] ['-'; '*'; '+'; ' '; '\t'])
  then scan 0 0 [] else None

let checklist_el ~self ~editable ~source ~source_pos ~render lines =
  let editable = editable && self <> "" && not (Ui_services.env_publishing ()) in
  let line = function
    | `Paragraph body -> render body
    | `Item (index, checked, label) ->
        let on_toggle checked =
          (* A folded row renders only the first line. Always edit the full title. *)
          let full = Editor_actions.display_title self in
          if editable && (full = source || Render_inline.first_line full = source) then
            let mark = source_pos index in
            let title = Render_inline.sub full 0 mark ^ (if checked then "x" else " ")
              ^ Render_inline.sub full (mark + 1) (String.length full - mark - 1) in
            ignore (Editor_actions.commit_result self title)
        in
        [row ~cross:`center ~gap:6
          [ Ui_components.checkbox ~checked ~label
              ~disabled:(not editable) ~on_toggle []
          ; column ~grow:1. ~min_width:0 (render label) ]]
  in
  column ~cross:`stretch ~gap:2 (List.concat_map line lines)

let admonition s =
  let prefix = "#+begin_" in
  if not (Str_util.starts_with_ci s prefix) then None else
  let s = String.trim s in
  match String.index_opt s '\n', String.rindex_opt s '\n' with
  | Some first, Some last when last > first ->
      let start = String.length prefix in
      let kind = Render_inline.sub s start (first - start) |> String.trim |> String.lowercase_ascii in
      let closing = Render_inline.sub s (last + 1) (String.length s - last - 1) |> String.lowercase_ascii in
      if closing <> "#+end_" ^ kind then None else
      Option.map (fun name -> name, Render_inline.sub s (first + 1) (last - first - 1))
        (List.assoc_opt kind
          ["note", "info-circle"; "tip", "bulb"; "important", "alert-circle";
           "caution", "alert-octagon"; "warning", "alert-triangle"; "pinned", "pin"])
  | _ -> None

let admonition_el ~render (name, body) =
  row ~cross:`center ~padding:8 ~margin_vertical:8 ~gap:16
    [ icon ~name:(`app name) ~point_size:22 ~foreground:"var(--lx-accent-11)" []
    ; box ~width:1 ~min_height:24 ~background:"var(--ls-border-color)" []
    ; column ~grow:1. ~min_width:0 (render body) ]

let body_el ~editable ~self ?query_function s : t option =
  if horizontal_rule s then Some (rule_el ~self)
  else match quote_body s with
  | Some rest ->
      let asset_context =
        if editable && Ui_services.env_native_block_controls () then Render_inline.Standalone_reference
        else Render_inline.Preview in
      Some (quote_el ~asset_context ~self ?query_function rest)
  | None -> Option.map (table_el ~self ?query_function) (table_parts s)

(* cljs block-title picks the .block-head-wrap carrier by
   logseq.property.node/display-type: code -> .flex.flex-1.w-full,
   math -> bare .math-block (no carrier), text -> .w-full.inline. *)
let title_outer_kind (b : Model.block) =
  (* cljs block-title-aux: the title wrapper is .inline-flex only for
     class-Query blocks (title + setting button). `flex maps to the
     row kind (display:flex) with grow — flex-1 + w-full both reduce
     to filling the head row's track *)
  if is_query_block b then Some `inline_flex
  else
    match b.Model.block_display_type with
    | Some "code" -> Some `flex
    | Some "math" -> None
    | _ ->
        let s = b.Model.block_title in
        match src_block_with_save s with
        | Some (_, _, _, trailing) when checklist trailing <> None -> Some `block
        | Some _ -> Some `flex
        | None ->
            if src_eval_parts s <> None then Some `flex
            else if quote_body s <> None || horizontal_rule s || table_parts s <> None
                 || admonition s <> None || checklist s <> None
                 || snd (Str_util.footnote_parts s) <> [] then Some `block
            else Some `inline

(* self: uuid of the block whose title this is — seeds the ref chain
   (cljs :ref-set) that suppresses self/cycle references.
   is_cards: class-Cards blocks append "Practice". *)
let title ?heading ?(is_cards = false)
    ?(card_eid : int option = None) ?(self = "") ?query_function
    ?(wrap_attrs = []) ?(prefix : t option = None) ?highlight
    ?(editable = true) ?(source_offsets = true) (source : string) : t list =
  match html_body source with
  | Some frag -> Render_html.els_of_string frag
  | None ->
      let body, notes = Str_util.footnote_parts source in
      let practice () = if is_cards then [practice_el ~eid:card_eid] else [] in
      let source_pos index =
        (* Definitions are removed in source order. Each preceding range shifts
           subsequent markers back to their original position. *)
        List.fold_left (fun pos (note : Str_util.footnote_definition) ->
          if pos < note.source_start then pos else pos + note.source_stop - note.source_start)
          index notes
      in
      let with_notes elements =
        elements
        @ List.mapi (fun index {Str_util.name; body; _} ->
            row ~key:("footnote-" ^ string_of_int index) ~display:`block
              ~data_attrs:["data-footnote-definition", name]
              (Render_inline.parse ~self ?query_function body
               @ [Render_inline.footnote_anchor ~back:true name])) notes
        @ practice ()
      in
      (* Nested paragraphs share the title renderer, but only the whole
         title owns its heading, editor offsets and Practice control. *)
      let inline s render =
        let nested = render ~heading:None ~prefix:None ~wrap_attrs:[] ~source_offsets:false ~tail:[] in
        let markup ~source_pos ~tail s plain =
          match checklist s with
          | Some lines ->
              checklist_el ~self ~editable ~source ~source_pos ~render:nested lines :: tail
          | None -> plain s
        in
        match src_block_with_save s with
        | Some (lang, code, save_source, trailing) ->
            let start = String.length s - String.length trailing in
            code_block ~self ~editable ~save_source lang code
            :: (if String.trim trailing = "" then []
                else markup ~source_pos:(fun pos -> start + pos) ~tail:[] trailing nested)
        | None ->
            let tail = if notes = [] then practice () else [] in
            match admonition s with
            | Some block -> admonition_el ~render:nested block :: tail
            | None ->
                markup ~source_pos ~tail s
                  (render ~heading ~prefix ~wrap_attrs ~source_offsets:(source_offsets && notes = []) ~tail)
      in
      let render s =
        if deprecated_quote s then
          [ box ~key:"rc-quote"
              ~data_attrs:[ ("data-node-type", "quote") ]
              [ deprecated_warning "block/deprecated-quote" ] ]
        else if deprecated_query s then [ deprecated_warning "block/deprecated-query-syntax" ]
        else if deprecated_latex_export s then [ deprecated_warning "block/deprecated-latex-export" ]
        else
          match body_el ~editable ~self ?query_function s with
          | Some body -> [body]
          | None -> (
          inline s (fun ~heading ~prefix ~wrap_attrs ~source_offsets ~tail s ->
            content ?heading ~self ?query_function ~wrap_attrs ~prefix ?highlight
              ~asset_context:(if editable then Standalone_reference else Preview)
              ~source_offsets:(source_offsets && editable && Option.is_none prefix) s :: tail))
      in
      if notes = [] then render source
      else
        with_notes
          (if body = "" then []
           else if src_block body <> None then
             (* A fence exposed by removing definitions is a preview. *)
             [content ?heading ~self ?query_function ~wrap_attrs ~prefix ?highlight body]
           else render body)

(* display-type/heading aware variant — the block model carries
   logseq.property.node/display-type + logseq.property/heading.
   ~resolved: the caller's ref-resolved title (uuid refs rendered to page
   titles); code/math surfaces keep the raw block_title. *)
let title_block ?(self = "") ?resolved ?(annot = false) ?query_function ?highlight
    ?(editable = true) (b : Model.block) : t list =
  let s = b.Model.block_title in
  let heading = Model.heading_level b in
  (* cljs block-title: Pdf-annotation ref blocks prepend .prefix-link
     (.hl-page "P<n>" + optional .hl-area) and stamp data-hl-type on
     .block-title-wrap *)
  let annot = annot && b.Model.block_ls_type = Some "annotation" in
  let prefix =
    if annot then Some (Pdf_annotation.prefix_el b) else None
  in
  let wrap_attrs =
    match b.Model.block_hl_type with
    | Some ty when annot -> [ ("data-hl-type", ty) ]
    | _ -> []
  in
  match b.Model.block_display_type with
  | Some "code" ->
      let lang = Option.value b.Model.block_code_lang ~default:"" in
      [ code_block ~self ~editable lang s ]
  | Some "math" ->
      [ column ~grow:1. ~style_class:"math-block"
          [ Render_inline.katex_el ~block:true ~display:true s ] ]
  | _ -> (
      match src_eval_parts s with
      | Some (lang, code, save_source) ->
          [ code_block ~self ~editable ~save_source lang code
              ~extra:
                [ src_eval_el ~code
                    ~uuid:(Option.value b.Model.block_uuid ~default:"") ] ]
      | None ->
          let children = title ?heading ~is_cards:(is_cards_block b)
            ~card_eid:b.Model.block_db_id ~self ?query_function ~wrap_attrs ~prefix ?highlight
            ~editable (Option.value resolved ~default:s) in
          if annot && Ui_services.env_native_block_controls ()
             && b.block_hl_type = Some "area" && Option.is_some b.block_hl_image then
            [ column ~gap:6 ~cross:`start
                (children @ [ Lui_elements.scoped (Pdf_annotation.area_display b) ]) ]
          else children)
