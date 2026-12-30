(* Edit-mode display runs for a block's rich-text source.

   Splits the source string into a flat [run list] covering 100% of its
   bytes: concatenating [run.text] over all runs reproduces the source
   exactly. Run splitting is DERIVED from {!Render_inline.match_tokens} —
   the same matcher table the renderer parses with — so the editor can
   never disagree with display mode about where a construct starts or
   ends. The db stores the source string itself; runs are a view over it,
   not a transformation.

   Run kinds (Typora-style WYSIWYG, mirrors Out's inline_markup runs):
   - Plain: literal text. [cls] carries the enclosing emphasis class
     (e.g. "ed-bold") when the run sits inside a wrapped construct.
   - Delim: markup delimiter bytes. Hidden unless the caret/selection
     sits inside [reveal] — always the enclosing construct's range.
   - Atomic: a non-editable unit (page ref, tag, link, image, macro,
     latex, emoji, bare url, <br>). Collapses to a [display] pill while
     the caret is outside; [reveal] is the run's strict interior so a
     caret inside shows the raw source, while positions exactly on the
     edges keep the pill. *)

type kind = Plain | Delim | Atomic

type run =
  { start_off : int        (* byte offset, inclusive *)
  ; end_off : int          (* byte offset, exclusive *)
  ; kind : kind
  ; text : string          (* source[start_off, end_off), verbatim *)
  ; reveal : int * int     (* caret in [lo, hi) reveals delim / expands atomic *)
  ; display : string       (* Atomic pill label; "" for Plain/Delim *)
  ; cls : string           (* style-class hint, "" when none *)
  ; page_ref_range : (int * int) option
  }

let join_cls a b = if a = "" then b else if b = "" then a else a ^ " " ^ b

(* [sub] on the materialized bytes: Melange [String.sub] copies the
   whole source per call (O(len s)), while [Bytes.sub] copies only the
   slice — all run text extraction goes through it *)
let sub_of sb a n = Bytes.unsafe_to_string (Bytes.sub sb a n)

let plain sb a b cls : run =
  { start_off = a; end_off = b; kind = Plain
  ; text = sub_of sb a (b - a); reveal = (a, b); display = ""; cls
  ; page_ref_range = None }

let mk ?page_ref_range kind sb a b ~reveal ~display ~cls : run =
  { start_off = a; end_off = b; kind
  ; text = sub_of sb a (b - a); reveal; display; cls; page_ref_range }

(* Fold the tokens of [sb[lo, hi)] into runs appended to [acc].
   Gaps between tokens are plain text. [Rs_wrapped] emits a Delim pair
   whose reveal range is the whole construct, and recurses into the
   inner range when the construct re-parses (emphasis); code-style
   constructs (re_parse = false) keep their inner bytes as one literal
   Plain run. *)
let rec seg (acc : run list) sb lo hi ~cls : run list =
  let toks = Render_inline.match_tokens (sub_of sb lo (hi - lo)) in
  let acc = ref acc and cur = ref lo in
  List.iter
    (fun (t : Render_inline.span_tok) ->
      let a = lo + t.tok_start and b = lo + t.tok_stop in
      if !cur < a then acc := plain sb !cur a cls :: !acc;
      (match t.tok_spec with
       | Render_inline.Rs_plain ->
           acc := plain sb a b cls :: !acc
       | Rs_atomic (_, "ed-url") ->
           acc := plain sb a b (join_cls cls "ed-url") :: !acc
       | Rs_atomic (display, "ed-page-ref") when Wire.is_uuid_string display ->
           acc :=
             mk Atomic sb a b ~reveal:(a + 1, b) ~display
               ~cls:(join_cls cls "ed-block-ref") :: !acc
       | Rs_page_alias (display, target_start, target_end) ->
           acc :=
             mk ~page_ref_range:(a + target_start, a + target_end)
               Atomic sb a b ~reveal:(a + 1, b) ~display
               ~cls:(join_cls cls "ed-page-ref") :: !acc
       | Rs_atomic (display, c) ->
           acc :=
             mk Atomic sb a b ~reveal:(a + 1, b) ~display
               ~cls:(join_cls cls c) :: !acc
       | Rs_wrapped (o, c, re_parse, c2, _) ->
           let cls' = join_cls cls c2 in
           acc := mk Delim sb a (a + o) ~reveal:(a, b) ~display:"" ~cls:cls' :: !acc;
           let inner_lo = a + o and inner_hi = b - c in
           if inner_hi > inner_lo then
             if re_parse then acc := seg !acc sb inner_lo inner_hi ~cls:cls'
             else acc := plain sb inner_lo inner_hi cls' :: !acc;
           acc := mk Delim sb (b - c) b ~reveal:(a, b) ~display:"" ~cls:cls' :: !acc);
      cur := b)
    toks;
  if !cur < hi then acc := plain sb !cur hi cls :: !acc;
  !acc

(* [seg] returns runs in reverse order. Keep the right edge fixed while
   walking left, then slice each merged span once from the original source. *)
let merge_plains sb last rest =
  let finish first stop =
    if first.end_off = stop then first
    else { first with end_off = stop; text = sub_of sb first.start_off (stop - first.start_off) }
  in
  let rec loop acc first stop = function
    | left :: rest when left.kind = Plain && first.kind = Plain
                        && left.end_off = first.start_off && left.cls = first.cls ->
        loop acc left stop rest
    | left :: rest -> loop (finish first stop :: acc) left left.end_off rest
    | [] -> finish first stop :: acc
  in
  loop [] last last.end_off rest

let runs s : run list =
  (* one O(n) conversion up front; every slice/extraction below is
     O(slice) on both runtimes *)
  let sb = Bytes.of_string s in
  match seg [] sb 0 (String.length s) ~cls:"" with
  | ([] | [_]) as runs -> runs
  | last :: rest -> merge_plains sb last rest

let literal_runs s : run list =
  if s = "" then []
  else
    let sb = Bytes.of_string s in
    [ plain sb 0 (String.length s) "" ]

(* Reuse the editor's tokenizer. Complete constructs retain their source,
   while a selection inside a label or an emphasis span stays literal. *)
let rendered_copy ~source ~before ~selected ~after =
  let visible = before ^ selected ^ after in
  if visible = source || selected = "" then selected
  else
    let first = String.length before and last = String.length before + String.length selected in
    let display = Buffer.create (String.length visible) in
    let output = Buffer.create (String.length selected) in
    let opens = ref [] in
    List.iter (fun run ->
      let pos = Buffer.length display in
      match run.kind with
      | Delim when run.start_off = fst run.reveal ->
          opens := (pos, Buffer.length output) :: !opens
      | Delim ->
          let start, written = List.hd !opens in
          opens := List.tl !opens;
          if first <= start && start < pos && pos <= last then begin
            let lo, hi = run.reveal in
            Buffer.truncate output written;
            Buffer.add_substring output source lo (hi - lo)
          end
      | Plain | Atomic ->
          let text =
            if run.kind = Plain || Str_util.starts_at visible pos run.text then run.text
            else run.display in
          Buffer.add_string display text;
          let stop = Buffer.length display in
          let lo, hi = max first pos, min last stop in
          if lo < hi then
            if lo = pos && hi = stop then Buffer.add_string output run.text
            else Buffer.add_substring output text (lo - pos) (hi - lo))
      (runs source);
    if Buffer.contents display = visible then Buffer.contents output else selected

type math_hit =
  { tex : string
  ; display : bool
  ; occurrence : int
  ; count : int
  ; offset : int (* byte offset in the source token, including delimiters *)
  }

(* Title rendering appends footnote definitions after the body. Keep the
   source ordinal attached to each run while reproducing that order. *)
let math_render_order source matches =
  let _, definitions = Str_util.footnote_parts source in
  match definitions with
  | [] -> matches
  | _ ->
      let rec order definitions body notes = function
        | [] -> List.rev_append body (List.rev notes)
        | ((_, run) as indexed) :: rest as runs ->
            match definitions with
            | [] -> List.rev_append body (runs @ List.rev notes)
            | def :: remaining when run.start_off >= def.Str_util.source_stop ->
                order remaining body notes runs
            | def :: _ when run.start_off >= def.Str_util.source_start ->
                order definitions body (indexed :: notes) rest
            | _ -> order definitions (indexed :: body) notes rest
      in
      order definitions [] [] matches

(* Resolve the ordinal in the read title before entry normalization. Leading
   indentation can decide whether a line is rendered as a footnote. Then use
   the source ordinal in the edit buffer, where reference labels may differ. *)
let math_caret ~block ~read_source source {tex; display; occurrence; count; offset} =
  let delim = if display then "$$" else "$" in
  let token = delim ^ tex ^ delim in
  if offset < 0 then None
  else if block then
    if source = tex && offset < String.length tex then Some offset else None
  else if occurrence < 0 || offset > String.length token then None
  else
    let matching source =
      List.filter (fun run -> run.kind = Atomic && run.text = token) (runs source) in
    let matches = matching source in
    if List.length matches <> count then None
    else
      let source_ordinal =
        if count > 1 && String.contains read_source '^' then
          let read_matches = if read_source = source then matches else matching read_source in
          if List.length read_matches <> count then None
          else
            List.mapi (fun index run -> index, run) read_matches
            |> math_render_order read_source
            |> (fun ordered -> List.nth_opt ordered occurrence)
            |> Option.map fst
        else Some occurrence in
      Option.bind source_ordinal (fun index ->
        Option.map (fun run -> run.start_off + offset) (List.nth_opt matches index))

(* Debug/test helper: concatenate the source slices back — must equal
   the original string. *)
let recompose rs =
  let b = Buffer.create 64 in
  List.iter (fun (r : run) -> Buffer.add_string b r.text) rs;
  Buffer.contents b
