(* Rich block-title rendering — markdown-ish inline markup -> DOM elements.

   Public contract (do not change signatures; other areas call these):

     title : string -> Lui_elements.t list
       Render a raw block title string ("has a [[page]] and #tag") into
       elements to mount inside .block-content.  The first element is
       always the .block-title-wrap (span, or h1..h6 for markdown
       headings); block-level constructs (code blocks, query results,
       embeds) append sibling elements after it.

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

let heading_line_height tag =
  match tag with "h1" | "h2" -> "1.38em" | "h3" -> "1.15em" | _ -> "1.5"

(* Web draws the h1/h2 rule as border-bottom from the stylesheet. Native
   cannot consume that rule, so use the same inset-shadow hairline idiom
   as the other shared one-pixel separators. The raw web twin does not
   lower `shadow`; typed standard headings therefore opt in only on
   native hosts below to avoid double-painting the web border. *)
let heading_rule_shadow =
  "inset 0 -1px 0 0 var(--lx-gray-06, var(--ls-border-color))"

let heading_has_rule tag = tag = "h1" || tag = "h2"

let heading_font_size_px tag =
  match tag with
  | "h1" -> 32.
  | "h2" -> 24.
  | "h3" -> 19.2
  | "h4" -> 16.
  | "h5" -> 13.28
  | "h6" -> 12.
  | _ -> invalid_arg ("wrap: not a heading tag: " ^ tag)

let heading_ext_props tag =
  let size = heading_font_size_px tag in
  let line_height =
    size *. (match tag with "h1" | "h2" -> 1.38 | "h3" -> 1.15 | _ -> 1.5)
  in
  [ ("font-size", Lui_protocol.FloatValue size)
  ; ("font-weight", Lui_protocol.IntValue 600)
  ; ("line-height", Lui_protocol.FloatValue line_height)
  ; ("orientation", Lui_protocol.StringValue "horizontal")
  ; ("flex-wrap", Lui_protocol.StringValue "wrap") ]
  @ if heading_has_rule tag then
      [ ("margin-top", Lui_protocol.StringValue "4")
      ; ("margin-bottom", Lui_protocol.StringValue "8")
      ; ("padding-bottom", Lui_protocol.StringValue "4")
      ; ("grow", Lui_protocol.FloatValue 1.)
      ; ("shadow", Lui_protocol.StringValue heading_rule_shadow) ]
    else []

let heading_typography_props tag =
  let font_size = heading_font_size tag in
  [ Ui_components.Prop.font_size font_size
  ; Ui_components.Prop.font_weight 600
  ; Ui_components.Prop.line_height (heading_line_height tag)
  ; Ui_components.Prop.margin_top (if heading_has_rule tag then 4 else 0)
  ; Ui_components.Prop.margin_bottom (if heading_has_rule tag then 8 else 0)
  ; Ui_components.Prop.padding_bottom (if heading_has_rule tag then 4 else 0) ]
  @ if heading_has_rule tag && Ui_services.env_native_block_controls () then
      [ Ui_components.Prop.grow 1.; Ui_components.Prop.shadow heading_rule_shadow ]
    else []

let wrap ?(cls = "block-title-wrap") ?(tag = "span") ?(self = "")
    ?(wrap_attrs = []) ?(prefix : t option = None) ?highlight s : t =
  let plain_text s =
    match highlight with
    | Some _ -> None
    | None -> Render_inline.plain_text s
  in
  if tag = "div" then
    (* cljs uses div.block-title-wrap.has-video-embed for video titles —
       video-inline-segments-cp wraps leading text in .video-inline-text
       and each video macro in .video-embed-block *)
    let children =
      match plain_text s with
      | Some v -> [ D.txt v ]
      | None ->
          let names = [ "video"; "youtube"; "vimeo"; "bilibili"; "loom" ] in
          let n = String.length s in
          let is_video_at j =
            List.exists
              (fun name ->
                let nl = String.length name in
                j + nl <= n
                && Str_util.starts_with_ci (String.sub s j nl) name
                && (j + nl = n
                    || s.[j + nl] = ' '
                    || s.[j + nl] = '}'))
              names
          in
          let occurrences = Hashtbl.create 4 in
          let rec go i acc_text segs =
            match Render_inline.find_sub s i "{{" with
            | k when k >= 0 && is_video_at (k + 2) -> (
                match Render_inline.find_sub s (k + 2) "}}" with
                | j when j > k + 2 ->
                    let before = String.sub s i (k - i) in
                    let body = String.sub s (k + 2) (j - k - 2) in
                    let name, arg_str = Render_inline.macro_args body in
                    let arguments = Render_inline.macro_arguments arg_str in
                    let first = match arguments with x :: _ -> x | [] -> "" in
                    let occurrence_key = name ^ "\n" ^ first in
                    let occurrence =
                      Option.value
                        (Hashtbl.find_opt occurrences occurrence_key)
                        ~default:0
                    in
                    Hashtbl.replace occurrences occurrence_key (occurrence + 1);
                    let segs =
                      if String.trim before = "" then segs
                      else
                        D.el ~tag:"div" ~style_class:"video-inline-text"
                          (Render_inline.parse ~self ?highlight before)
                        :: segs
                    in
                    let segs =
                      Render_inline.macro_el ~refs:[] ~self
                        ~video_occurrence:occurrence body
                      :: segs
                    in
                    go (j + 2) "" segs
                | _ ->
                    let rest = String.sub s i (n - i) in
                    if rest = "" && acc_text = "" then List.rev segs
                    else
                      List.rev
                        (D.el ~tag:"div" ~style_class:"video-inline-text"
                           (Render_inline.parse ~self ?highlight
                              (acc_text ^ rest))
                         :: segs))
            | _ ->
                let rest = String.sub s i (n - i) in
                if rest = "" && acc_text = "" then List.rev segs
                else
                  List.rev
                    (D.el ~tag:"div" ~style_class:"video-inline-text"
                       (Render_inline.parse ~self ?highlight
                          (acc_text ^ rest))
                     :: segs)
          in
          go 0 "" []
    in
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
           @ Render_inline.parse ~self ?highlight s)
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
        D.el ~key:("btw-c-" ^ tag) ~tag ~style_class:cls ~attrs:wrap_attrs
          ((match prefix with Some p -> [ p ] | None -> [])
           @ Render_inline.parse ~self ?highlight s)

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

(* #+BEGIN_SRC lang\n...\n#+END_SRC or a markdown ```lang\n...\n``` fence —
   code block; plain pre.CodeMirror-line fallback (real CodeMirror mount
   is a separate editor concern). *)
let src_block_with_save s =
  let finish markdown_fence prefix_end body s =
    let prefix = String.sub s 0 prefix_end in
    let suffix_start = prefix_end + String.length body in
    let suffix =
      String.sub s suffix_start (String.length s - suffix_start)
    in
    let drop_prefix n = String.sub suffix n (String.length suffix - n) in
    let line_separator, suffix =
      if markdown_fence && String.starts_with ~prefix:"\r\n" suffix then
        "\r\n", drop_prefix 2
      else if String.starts_with ~prefix:"\n" suffix then
        "\n", drop_prefix 1
      else if markdown_fence && String.ends_with ~suffix:"\r\n" prefix then
        "\r\n", suffix
      else "\n", suffix
    in
    let save_source value =
      let value =
        (* A one-line source has no separator of its own. Use the
           enclosing Markdown fence's separator for newly added lines. *)
        if line_separator = "\r\n" && not (String.contains body '\n')
           && String.contains value '\n' then begin
          let buffer = Buffer.create (String.length value) in
          String.iteri (fun i c ->
            if c = '\n' && (i = 0 || value.[i - 1] <> '\r') then
              Buffer.add_char buffer '\r';
            Buffer.add_char buffer c) value;
          Buffer.contents buffer
        end else value
      in
      let blank = String.trim value = "" in
      let separator =
        if blank then ""
        else if suffix <> "" && markdown_fence then line_separator
        else if suffix = ""
             || (String.length value > 0 && value.[String.length value - 1] = '\n')
        then ""
        else "\n"
      in
      prefix ^ value ^ separator ^ suffix
    in
    save_source
  in
  if String.length s >= 3 && String.sub s 0 3 = "```" then (
    let rest = String.sub s 3 (String.length s - 3) in
    match String.index_opt rest '\n' with
    | None -> None
    | Some nl ->
        let lang = String.trim (String.sub rest 0 nl) in
        let body_start = 3 + nl + 1 in
        let body =
          String.sub rest (nl + 1) (String.length rest - nl - 1)
        in
        let body, trailing =
          let n = String.length body in
          let closing_line_start =
            let rec find line =
              if line >= n then None
              else
                let rec skip_indent i =
                  if i < n && (body.[i] = ' ' || body.[i] = '\t') then
                    skip_indent (i + 1)
                  else i
                in
                let ticks_start = skip_indent line in
                if ticks_start + 2 < n && body.[ticks_start] = '`'
                   && body.[ticks_start + 1] = '`'
                   && body.[ticks_start + 2] = '`'
                then Some line
                else
                  match String.index_from_opt body line '\n' with
                  | Some newline -> find (newline + 1)
                  | None -> None
            in
            find 0
          in
          match closing_line_start with
          | None -> body, ""
          | Some line_start ->
              let trailing =
                match String.index_from_opt body line_start '\n' with
                | Some newline ->
                    String.sub body (newline + 1) (n - newline - 1)
                | None -> ""
              in
              let source_end =
                if line_start >= 2 && body.[line_start - 2] = '\r'
                   && body.[line_start - 1] = '\n' then line_start - 2
                else if line_start > 0 && body.[line_start - 1] = '\n' then
                  line_start - 1
                else line_start
              in
              String.sub body 0 source_end, trailing
        in
        Some (lang, body, finish true body_start body s, trailing))
  else
    let prefix = "#+begin_src" in
    if Str_util.starts_with_ci s prefix then (
      let rest =
        String.sub s (String.length prefix)
          (String.length s - String.length prefix)
      in
      match String.index_opt rest '\n' with
      | None -> None
      | Some nl ->
          let lang = String.trim (String.sub rest 0 nl) in
          let body_start = String.length prefix + nl + 1 in
          let body =
            String.sub s body_start (String.length s - body_start)
          in
          let body =
            let suffix = "#+end_src" in
            let n = String.length body and m = String.length suffix in
            if n >= m
               && String.lowercase_ascii (String.sub body (n - m) m)
                  = suffix
            then String.sub body 0 (n - m)
            else body
          in
          Some (lang, body, finish false body_start body s, ""))
    else None

let src_block s =
  match src_block_with_save s with
  | Some (lang, body, _, _) -> Some (lang, body)
  | None -> None

(* blocks tagged logseq.class/Query (created by the /query commands)
   render the outer .custom-query-results + .ls-query-setting shell;
   the query source lives on the hidden logseq.property/query value
   block and the queries area fills in real results later. *)
(* calc result lines for display-type=code + code/lang=calc — cljs
   extensions/calc.cljc results (.extensions__code-calc > per-line
   .extensions__code-calc-output-line), mounted inside .code-editor *)
(* Web CodeMirror owns its output DOM and update_calc mutates the mounted
   container directly. Native block editors include the same output in the
   textarea-backed code surface, so render no separate copy for them. *)
let calc_results_for code = Render_calc.output_el code

(* cljs components/block.cljs src-cp actions bar — .code-block-actions
   with a language picker button + copy button. Handlers live in
   Code_mirror (open_lang_picker/copy_button). *)
let code_block_actions ~self lang =
  (* the language picker is anchored by the .select-language query in
     Code_mirror — the class stays *)
  row ~key:"cba" ~style_class:"code-block-actions" ~gap:4
    ~transition:"opacity 300ms ease-in"
    [ (if Ui_services.env_publishing () then text ~value:lang [] else Ui_components.button ~key:"sl" ~variant:`ghost ~size:`sm
        ~style_class:"select-language"
        ~accessibility_identifier:("code-language-" ^ self)
        ~text:
          (if lang <> "" then lang
           else I18n.t "editor/code-language-placeholder")
        ~icon:(`app "chevron-down") ~icon_placement:`trailing
        ~on_press:(fun _ -> Code_mirror.open_lang_picker self)
        [])
    ; Ui_components.button ~key:"cp" ~variant:`ghost ~size:`sm
        ~icon:(`app "copy") ~icon_placement:`leading
        ~text:(I18n.t "ui/copy")
        ~on_press:(fun _ -> Code_mirror.copy_button self)
        []
    ]

(* cljs src-cp + extensions/code.cljs editor DOM:
   .ui-fenced-code-editor > .ls-code-editor-wrap > (.code-block-actions +
   .extensions__code > .extensions__code-lang? + .code-editor >
   logseq-codemirror > textarea + calc-results?). The extension adapter
   emits the textarea and mounts the real CodeMirror on it (vendored
   codemirror@5) —
   DOM structure matches cljs so both display and edit look identical.
   ~extra appends inside .extensions__code (the src-eval .results div). *)
let code_block ?(self = "") ?(extra = []) ?(editable = true)
    ?(save_source = Fun.id) lang code context parent =
  let lang =
    (* cljs src-cp aliases the fence's stored lang to clojure *)
    match lang with
    | "edn" | "clj" | "cljc" | "cljs" | "clojurescript" -> "clojure"
    | l -> l
  in
  let calc = lang = "calc" in
  let native = Lui_ui.host context = Lui_protocol.GenericHost in
  (row ~key:("fcb-" ^ self) ~grow:1.0
    ~style_class:"ui-fenced-code-editor"
    [ box ~key:"wrap" ~grow:1.0 ~style_class:"ls-code-editor-wrap"
        [ code_block_actions ~self lang
        ; row ~key:"ec" ~grow:1.0 ~style_class:"extensions__code"
            ([ (if (not native) && lang <> "" && not calc then
                 text ~key:"lang"
                   ~style_class:"extensions__code-lang"
                   ~value:(String.lowercase_ascii lang) []
               else Logseq_el.fragment [])
             ; row ~key:"ce" ~grow:1.0 ~style_class:"code-editor"
                 [ (* logseq-codemirror block role: the adapter emits the
                      textarea#edit-block-<uuid>[data-lang] surface and
                      mounts CM on it (editor/code_mirror.ml owns the
                      instance) *)
                   Logseq_codemirror.cm ~key:"ta" ~uuid:self ~lang
                     ~value:code
                     ~read_only:(not editable || self = "" || Ui_services.env_publishing ())
                     ~source_role:"block"
                     ~on_event:(fun ~name ~value ~key ->
                       Code_mirror.on_native_event self ~name
                         ~value:(Option.map save_source value) ~key)
                     ()
                 ; (if not calc || Code_mirror.calc_results_in_tree () then
                      Logseq_el.fragment []
                    else calc_results_for code)
                 ]
             ]
            @ extra)
        ]
    ]) context parent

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
 fun context parent ->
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
             [] ] ])
    context parent

(* cljs cards-block?: logseq.class/Cards tag adds a "Practice" ghost
   button next to the title that opens the flashcards modal
   ([:modal/show-cards (:db/id block)] -> ls:open-cards {eid}) *)
let practice_el ~eid =
  Ui_components.button ~key:"pr" ~variant:`ghost ~size:`sm
    ~label:(I18n.t "block/practice-cards")
    ~text:(I18n.t "block/practice")
    ~on_press:(fun _ ->
      Ui_services.dom_dispatch_json "ls:open-cards"
        (match eid with
         | Some id -> Json.Object [ ("eid", Json.Number (Float.of_int id)) ]
         | None -> Json.Null))
    []

let is_query_block (b : Model.block) =
  List.mem "logseq.class/Query" b.Model.block_tag_idents

let is_cards_block (b : Model.block) =
  List.mem "logseq.class/Cards" b.Model.block_tag_idents

(* cljs custom-query*: class-Query blocks render their live query inside
   .custom-query > .bd > .custom-query-results BELOW .block-main-container
   (a sibling inside .ls-block) — mounted declaratively as a KQuery view
   (.views-query-inner + raw-source .CodeMirror when the editor is open) *)
let query_below_el uuid =
  Ui_components.with_props [ Ui_components.Prop.padding_left 42 ] @@
  box ~key:("cq-" ^ uuid)
    [ box ~style_class:"bd"
        [ box ~style_class:"custom-query-results"
            [ Views_view.view
                ~kind:(Views_state.KQuery { block_uuid = uuid })
                ~owner:(Wire.Uuid uuid) ]
        ]
    ]

(* cljs block-video/contains-video-macro? — a video-macro occurrence
   (video, youtube, vimeo, bilibili, loom — loom added since it renders
   the same shell) in the raw title. The name must end at '}' or ' '
   like the macro-name boundary in mldoc *)
let contains_video_macro s =
  let names = [ "video"; "youtube"; "vimeo"; "bilibili"; "loom" ] in
  let n = String.length s in
  let rec go j =
    match Render_inline.find_sub s j "{{" with
    | k when k >= 0 ->
        let st = k + 2 in
        if
          List.exists
            (fun name ->
              let nl = String.length name in
              st + nl <= n
              && Str_util.starts_with_ci (String.sub s st nl) name
              && (st + nl = n
                  || s.[st + nl] = ' '
                  || s.[st + nl] = '}'))
            names
        then true
        else go (k + 2)
    | _ -> false
  in
  go 0

(* consecutive lines starting with '>' form a mldoc Quote — cljs
   [:blockquote.ls-blockquote (markup-elements-cp config l)] *)
let quote_line_body l =
  let l = String.trim l in
  let b = String.sub l 1 (String.length l - 1) in
  if String.length b > 0 && b.[0] = ' ' then
    String.sub b 1 (String.length b - 1)
  else b

let quote_el ~self lines : t =
  D.el ~tag:"blockquote" ~style_class:"ls-blockquote"
    (Render_inline.parse ~self
       (String.concat "\n" (List.map quote_line_body lines)))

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

let table_el ~self lines : t =
  let cell_el tag cell =
    (* cljs tr: every cell carries scope=col + .org-left; contents are
       map-inline parsed. data-style is the native backend's inline-style
       channel (the web DOM ignores the attribute): the lui-core.css
       .classic-table cell border/padding + header fill are stylesheet
       rules the native renderer cannot see *)
    D.el ~tag
      ~attrs:
        [ ("scope", "col")
        ; ( "data-style"
          , "border:1px solid var(--ls-border-color);padding:6px;\
             min-width:0;flex:1"
            ^ (if tag = "th" then
                 ";background:var(--lx-gray-03,\
                  var(--ls-tertiary-background-color));\
                  white-space:nowrap"
               else "") )
        ]
      (Render_inline.parse ~self cell)
  in
  let row_el tag cells =
    D.el ~tag:"tr"
      ~attrs:[ ("data-style", "display:flex;flex-direction:row;width:100%") ]
      (List.map (cell_el tag) cells)
  in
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
  D.el ~tag:"div"
    ~style_class:
      "table-wrapper classic-table force-visible-scrollbar markdown-table"
    [ D.el ~tag:"table"
        ~attrs:
          [ ("border", "2"); ("cellspacing", "0")
          ; ("cellpadding", "6"); ("rules", "groups")
          ; ("frame", "hsides") ]
        ((match header with
          | Some cells ->
              [ D.el ~tag:"thead" [ row_el "th" cells ] ]
          | None -> [])
         @ List.map
             (fun g ->
               D.el ~tag:"tbody" (List.map (row_el "td") g))
             groups) ]

(* split a multi-line title into mldoc-level segments — Quote (> ),
   Table (| ) and plain paragraphs — rendered as siblings like cljs
   markup-elements-cp *)
let block_els ~self ~wrap_attrs ~prefix s : t list =
  let kind_of l =
    let l = String.trim l in
    if String.length l > 0 && l.[0] = '>' then `Quote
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

(* content for a (possibly quoted) body — headings nest inside quote *)
let content ?(heading : int option) ?(self = "") ?(wrap_attrs = [])
    ?(prefix : t option = None) ?highlight s =
  let rest, lvl =
    match heading with
    | Some lvl when lvl >= 1 && lvl <= 6 -> (s, Some lvl)
    | _ -> (
        match heading_level s with
        | Some (lvl, rest) -> (rest, Some lvl)
        | None -> (s, None))
  in
  if contains_video_macro rest then
    (* cljs: video titles render div.block-title-wrap.has-video-embed
       (.as-heading keeps the heading styling); segments wrap each
       video macro in .video-embed-block *)
    wrap ~tag:"div"
      ~cls:
        ("block-title-wrap has-video-embed"
         ^ match lvl with Some _ -> " as-heading" | None -> "")
      ~self ~wrap_attrs ~prefix ?highlight rest
  else
    match lvl with
    | Some lvl ->
        wrap ~tag:("h" ^ string_of_int lvl)
          ~cls:"block-title-wrap as-heading" ~self ~wrap_attrs ~prefix
          ?highlight rest
    | None ->
        if rest = "" then
          D.el ~key:"btw-empty" ~tag:"span"
            ~style_class:"block-title-wrap" ~attrs:wrap_attrs
            ((match prefix with Some p -> [ p ] | None -> [])
             @ [ text ~key:"btw-empty-line" ~value:{js|​|js} [] ])
        else wrap ~self ~wrap_attrs ~prefix ?highlight rest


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
  if String.length s > 1 && s.[0] = '>' then
    let rest = String.sub s 1 (String.length s - 1) in
    let rest =
      if String.length rest > 0 && rest.[0] = ' ' then
        String.sub rest 1 (String.length rest - 1)
      else rest
    in
    Some (String.trim rest)
  else None

let quote_el ~self body : t =
  D.el ~key:("qbody-" ^ self) ~tag:"div" ~style_class:"block-body"
    [ D.el ~tag:"blockquote" ~style_class:"ls-blockquote"
        [ D.el ~tag:"div" ~style_class:"is-paragraph"
            (Render_inline.parse ~self body @ [ text ~key:"q-newline" ~value:"\n" [] ]) ] ]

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

let table_el ~self (header, rows) : t =
  let cell tag c =
    (* data-style: native inline-style channel — cell border/padding +
       header fill live in lui-core.css rules the native renderer
       cannot see *)
    D.el ~tag
      ~attrs:
        [ ("scope", "col")
        ; ( "data-style"
          , "border:1px solid var(--ls-border-color);padding:6px;\
             min-width:0;flex:1"
            ^ (if tag = "th" then
                 ";background:var(--lx-gray-03,\
                  var(--ls-tertiary-background-color));\
                  white-space:nowrap"
               else "") )
        ]
      (Render_inline.parse ~self c)
  in
  D.el ~key:("tbody-" ^ self) ~tag:"div" ~style_class:"block-body"
    [ D.el ~tag:"div"
        ~style_class:
          "table-wrapper classic-table force-visible-scrollbar markdown-table"
        [ D.el ~tag:"table"
            ~attrs:
              [ ("border", "2"); ("cellspacing", "0"); ("cellpadding", "6")
              ; ("rules", "groups"); ("frame", "hsides")
              ; ("data-style", "width:98%") ]
            [ D.el ~tag:"colgroup"
                (List.map
                   (fun _ -> D.el ~tag:"col" [])
                   header)
            ; D.el ~tag:"thead"
                [ D.el ~tag:"tr"
                    ~attrs:
                      [ ( "data-style"
                        , "display:flex;flex-direction:row;width:100%" )
                      ]
                    (List.map (cell "th") header) ]
            ; D.el ~tag:"tbody"
                (List.map
                   (fun r ->
                     D.el ~tag:"tr"
                       ~attrs:
                         [ ( "data-style"
                           , "display:flex;flex-direction:row;width:100%"
                           )
                         ]
                       (List.map (cell "td") r))
                   rows) ] ] ]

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
 fun ctx parent ->
  let viewport = Ui_services.viewport_width_signal
    ~scheduler:ctx.Lui_ui.ui_scheduler ~scope:ctx.Lui_ui.ui_scope in
  (Ui_parts.int_prop Lui_protocol.MarginTop
     ~value:(reactive (fun width -> if width >= 640. then 32 else 16) viewport)
   (Ui_parts.int_prop Lui_protocol.MarginBottom
     ~value:(reactive (fun width -> if width >= 640. then 32 else 16) viewport)
   (divider ~key:("rule-" ^ self)
     ~margin_horizontal:0
     ~height:1 ~border_width:0
     ~background:"var(--lx-gray-05, var(--ls-border-color, var(--rx-gray-05)))" [])))
    ctx parent

let body_el ~self s : t option =
  if horizontal_rule s then Some (rule_el ~self)
  else match quote_body s with
  | Some rest -> Some (quote_el ~self rest)
  | None -> Option.map (table_el ~self) (table_parts s)

let footnote_parts source =
  let definition line =
    if not (Str_util.starts_with line "[^") then None
    else match String.index_from_opt line 2 ']' with
      | Some stop when stop > 2 && stop + 1 < String.length line && line.[stop + 1] = ':' ->
          Some (String.sub line 2 (stop - 2),
                String.trim (String.sub line (stop + 2) (String.length line - stop - 2)))
      | _ -> None in
  let rec continuation body = function
    | line :: rest when Str_util.starts_with line "    " ->
        continuation (String.sub line 4 (String.length line - 4) :: body) rest
    | line :: rest when Str_util.starts_with line "\t" ->
        continuation (String.sub line 1 (String.length line - 1) :: body) rest
    | rest -> String.concat "\n" (List.rev body), rest in
  let rec trim_tail = function
    | line :: rest when String.trim line = "" -> trim_tail rest
    | lines -> lines in
  let rec collect body definitions = function
    | [] -> String.concat "\n" (List.rev (trim_tail body)), List.rev definitions
    | line :: rest ->
        match definition line with
        | Some (name, first) ->
            let value, rest = continuation [first] rest in
            collect body ((name, value) :: definitions) rest
        | None -> collect (line :: body) definitions rest in
  if String.contains source '^' then collect [] [] (String.split_on_char '\n' source)
  else source, []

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
        if src_block s <> None || src_eval_parts s <> None then
          Some `flex
        else if quote_body s <> None || horizontal_rule s
             || snd (footnote_parts s) <> [] then Some `block
        else Some `inline

(* self: uuid of the block whose title this is — seeds the ref chain
   (cljs :ref-set) that suppresses self/cycle references.
   is_cards: class-Cards blocks append "Practice". *)
let rec title ?heading ?(is_cards = false)
    ?(card_eid : int option = None) ?(self = "")
    ?(wrap_attrs = []) ?(prefix : t option = None) ?highlight
    ?(editable = true) (s : string) : t list =
  match html_body s with
  | Some frag -> Render_html.els_of_string frag

  | None ->
      let body, notes =
        if src_block s <> None || src_eval_parts s <> None then s, []
        else footnote_parts s in
      if notes <> [] then
        (if body = "" then [] else
           title ?heading ~card_eid ~self ~wrap_attrs ~prefix ~editable body)
        @ List.mapi (fun index (name, definition) ->
            row ~key:("footnote-" ^ string_of_int index) ~display:`block
              ~data_attrs:["data-footnote-definition", name]
              (Render_inline.parse ~self definition
               @ [Render_inline.footnote_anchor ~back:true name])) notes
        @ (if is_cards then [practice_el ~eid:card_eid] else [])
      else if deprecated_quote s then
        [ (* data-node-type attr is an e2e selector *)
          box ~key:"rc-quote"
            ~data_attrs:[ ("data-node-type", "quote") ]
            [ deprecated_warning "block/deprecated-quote" ] ]
      else if deprecated_query s then
        [ deprecated_warning "block/deprecated-query-syntax" ]
      else if deprecated_latex_export s then
        [ deprecated_warning "block/deprecated-latex-export" ]
      else
        match body_el ~self s with
        (* block-level mldoc constructs render as the head's direct
           content — no .block-title-wrap line (cljs mldoc puts
           .block-body inside .block-content-inner) *)
        | Some body -> [ body ]
        | None -> (
        match src_block_with_save s with
        | Some (lang, code, save_source, trailing) ->
            code_block ~self ~editable ~save_source lang code
            :: (if String.trim trailing = "" then []
                else [ content ~self ?highlight trailing ])
        | None -> (
            (* {{query}} is a normal inline macro — macro_el renders the
               deprecation .warning inside .block-title-wrap like cljs *)
            let tail = if is_cards then [ practice_el ~eid:card_eid ] else [] in
            content ?heading ~self ~wrap_attrs ~prefix ?highlight s :: tail))

(* display-type/heading aware variant — the block model carries
   logseq.property.node/display-type + logseq.property/heading.
   ~resolved: the caller's ref-resolved title (uuid refs rendered to page
   titles); code/math surfaces keep the raw block_title. *)
let title_block ?(self = "") ?resolved ?(annot = false) ?highlight
    ?(editable = true) (b : Model.block) : t list =
  let s = b.Model.block_title in
  let heading = b.Model.block_heading in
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
          title ?heading ~is_cards:(is_cards_block b)
            ~card_eid:b.Model.block_db_id ~self ~wrap_attrs ~prefix ?highlight
            ~editable (Option.value resolved ~default:s))
