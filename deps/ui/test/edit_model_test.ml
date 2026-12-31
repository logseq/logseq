module U = Unicode_samples

(* Unit tests for the shared editor model layer:
   Edit_runs (byte-exact run splitting over Render_inline tokens) and
   Edit_model (caret arithmetic, reveal, deletes, keymap, IME, shape). *)

open Test_check
module R = Edit_runs
module M = Edit_model

(* ---------- run invariants ---------- *)

let check_runs name s =
  let rs = R.runs s in
  eqs (name ^ " recompose") s (R.recompose rs);
  (* contiguous, ordered, non-empty runs *)
  let rec ok pos = function
    | [] -> pos = String.length s
    | (r : R.run) :: tl ->
        r.start_off = pos && r.end_off > r.start_off && ok r.end_off tl
  in
  check (name ^ " coverage") (ok 0 rs);
  (* every offset is a codepoint boundary *)
  check (name ^ " boundaries")
    (List.for_all
       (fun (r : R.run) ->
         M.clamp_caret M.Bytes s r.start_off = r.start_off
         && M.clamp_caret M.Bytes s r.end_off = r.end_off)
       rs)

let test_byte_exact () =
  List.iter
    (fun (name, s) -> check_runs name s)
    [ "plain", "plain text"
    ; "page-ref", "[[Some Page]]"
    ; "refs+tag", "see [[page]] and #tag here"
    ; "emphasis", "**bold** and *ital* and `code`"
    ; "link", "[label](https://x.io)"
    ; "ref+label-ish", "[[link][label]]"
    ; "latex", "math $$x^2$$ and $y$"
    ; "hash-ref", "#[[abcde-f123]] tail"
    ; "macro", "{{cloze answer\\cue}} text"
    ; "bare url", "go http://example.com/p now"
    ; "image", "![alt](img.png)"
    ; "nested", "outer **a _b_ c** end"
    ; "unclosed", "unclosed **bold stays"
    ; "empty", ""
    ; "newline", "line1\nline2"
    ; "html tag", "<u>under</u> and <mark>hi</mark>"
    ; "timestamp", "due <2026-10-05 Mon> soon"
    ; "unicode", ("unicode " ^ U.Bytes.editor_mixed ^ " tail")
    ; "zwj emoji", ("a " ^ U.Bytes.woman_technologist ^ " b")
    ; "mixed", "中文 **粗体** [[页]] #标签 `代`码 tail" ]

let run_desc (r : R.run) =
  Printf.sprintf "%s[%d,%d)%s" 
    (match r.kind with Plain -> "p" | Delim -> "d" | Atomic -> "a")
    r.start_off r.end_off
    (if r.display = "" then "" else ":" ^ r.display)

let show_runs rs = String.concat " " (List.map run_desc rs)

let test_rendered_copy () =
  let link = "[site](https://example.org)" in
  let source = (U.Bytes.chinese_grin ^ " ") ^ link ^ " and **bold** with `code`" in
  let copy = R.rendered_copy ~source in
  eqs "Full title preserves Markdown" source
    (copy ~before:"" ~selected:(U.Bytes.chinese_grin ^ " site and bold with code") ~after:"");
  eqs "Complete link and emphasis retain delimiters" (link ^ " and **bold**")
    (copy ~before:(U.Bytes.chinese_grin ^ " ") ~selected:"site and bold" ~after:" with code");
  eqs "Partial link uses the selected letters" "it"
    (copy ~before:(U.Bytes.chinese_grin ^ " s") ~selected:"it" ~after:"e and bold with code");
  eqs "Repeated labels retain the selected destination" link
    (R.rendered_copy ~source:("[site](https://other.org) vs " ^ link)
       ~before:"site vs " ~selected:"site" ~after:"");
  eqs "Nested formatting retains complete inner spans" "b _c_"
    (R.rendered_copy ~source:"**a b _c_**" ~before:"a " ~selected:"b c" ~after:"");
  eqs "A subview cannot copy hidden block content" "visible"
    (R.rendered_copy ~source:"visible hidden" ~before:"" ~selected:"visible" ~after:"")

let test_run_kinds () =
  (* [[x]] is one atomic run *)
  (match R.runs "[[x]]" with
   | [ r ] ->
       check "page-ref atomic" (r.R.kind = R.Atomic);
       eqs "page-ref display" "x" r.display
   | rs -> check "page-ref atomic" false;
           Js.log ("got: " ^ show_runs rs));
  (* **bold** = delim/plain/delim *)
  (match R.runs "**b**" with
   | [ d1; mid; d2 ] ->
       check "bold delim left"
         (d1.R.kind = R.Delim && d1.R.text = "**"
          && mid.kind = R.Plain && mid.text = "b"
          && d2.kind = R.Delim && d2.R.text = "**");
       check "bold inner cls" (mid.R.cls = "ed-bold")
   | rs -> check "bold shape" false; Js.log ("got: " ^ show_runs rs));
  (* nested emphasis inside bold *)
  (match R.runs "**a *b* c**" with
   | rs ->
       check "nested byte-exact"
         (R.recompose rs = "**a *b* c**");
       check "nested has inner italic delim"
         (List.exists
            (fun (r : R.run) -> r.kind = R.Delim && r.text = "*")
            rs)
   );
  (* `code` inner is literal — markup inside stays plain *)
  (match R.runs "`a**b`" with
   | [ _d1; mid; _d2 ] -> eqs "code inner literal" "a**b" mid.R.text
   | rs -> check "code inner literal" false;
           Js.log ("got: " ^ show_runs rs))

let test_multiline_runs prefix page =
  let before = prefix ^ "\r\nplain\n" and after = "\ntail\nend" in
  let source = before ^ "**bold**\n[[" ^ page ^ "]]" ^ after in
  let rs = R.runs source in
  eqs "multiline runs preserve the exact source" source (R.recompose rs);
  match rs with
  | [first; opening; bold; closing; newline; reference; last] ->
      check "merged runs keep both source boundaries"
        (first.text = before && first.start_off = 0 && first.end_off = String.length before
         && last.text = after && last.start_off = reference.end_off
         && last.end_off = String.length source);
      check "merging stops at delimiters, styled text and references"
        (opening.kind = R.Delim && closing.kind = R.Delim
         && bold.text = "bold" && bold.cls = "ed-bold" && newline.text = "\n"
         && reference.kind = R.Atomic && reference.display = page)
  | _ -> check ("unexpected multiline runs " ^ show_runs rs) false

let test_page_alias_autocomplete_range () =
  let source = "[Atlas alias]([[Project Atlas]])" in
  let model = M.create source in
  check "page alias label does not trigger page autocomplete"
    (Block_syntax.page_reference_at ~source model.runs 4 = None);
  let target_start = String.length "[Atlas alias](" in
  let target_end = target_start + String.length "[[Project Atlas]]" in
  let target_caret = target_start + 2 + String.length "Pro" in
  (match Block_syntax.page_reference_at ~source model.runs target_caret with
   | None -> check "page alias target remains autocomplete range" false
   | Some range ->
       eqi "page alias autocomplete starts at target" target_start range.start_off;
       eqi "page alias autocomplete ends at target" target_end range.end_off;
       let updated = M.splice model range.start_off range.end_off "[[Next Project]]" in
       eqs "page alias label survives autocomplete replacement"
         "[Atlas alias]([[Next Project]])" updated.M.source)

(* ---------- reveal ---------- *)

let test_reveal () =
  let m = M.create "a **b** c" in
  (* runs: "a " | ** | b | ** | " c"; each delim's reveal = the
     construct's outer span [2, 7) *)
  let delims = List.filter (fun (r : R.run) -> r.kind = R.Delim) m.M.runs in
  eqi "two delims" 2 (List.length delims);
  let shown_at off = List.length (M.revealed_delims { m with M.caret = off }) in
  eqi "delims hidden far" 0 (shown_at 0);
  eqi "caret at open shows" 2 (shown_at 2);
  eqi "caret inside shows" 2 (shown_at 5);
  eqi "caret in close shows" 2 (shown_at 6);
  eqi "caret past close hides" 0 (shown_at 7);
  eqi "caret in tail hides" 0 (shown_at 8);
  (* selection overlapping the construct reveals too *)
  let sel = M.select m ~anchor:0 ~focus:4 in
  eqi "selection overlap reveals" 2 (List.length (M.revealed_delims sel));
  (* atomic expand: strict interior only *)
  let m2 = M.create "x [p](https://example.org) y" in
  let at =
    List.find (fun (r : R.run) -> r.kind = R.Atomic) m2.M.runs
  in
  check "atomic collapsed at left edge"
    (not (M.atomic_expanded { m2 with caret = at.R.start_off } at));
  check "atomic expanded inside"
    (M.atomic_expanded { m2 with caret = at.R.start_off + 1 } at);
  check "atomic collapsed at right edge"
    (not (M.atomic_expanded { m2 with caret = at.R.end_off } at))

let test_folded_pointer_drag () =
  let source = "**abcdefghijk**" in
  let entered =
    M.at_read_hit (M.select (M.create source) ~anchor:4 ~focus:4)
  in
  check "read hit starts folded" (M.revealed_delims entered = []);
  let input model offset extend =
    Edit_input.handle ~route:Edit_input.no_route
      ~conduit:Edit_input.no_conduit model
      (Edit_input.Pointer { offset; extend; upstream = false })
  in
  let drag_to target = input (input entered 4 false) target true in
  let pressed = input entered 4 false in
  check "same-position press stays folded" (M.revealed_delims pressed = []);
  let nested = M.at_read_hit (M.select (M.create "**~~abc~~**") ~anchor:5 ~focus:5) in
  let replace_to offset = (M.insert_text (input nested offset true) "X").source in
  eqs "forward drag keeps nested closers" "**~~aX~~**" (replace_to 11);
  eqs "backward drag keeps nested openers" "**~~Xbc~~**" (replace_to 0);
  let dragged = input (input pressed 5 true) 7 true in
  eq "folded drag selects cde" (Some (4, 7)) (M.selection_range dragged)
    (function Some (a, b) -> Printf.sprintf "(%d,%d)" a b | None -> "-");
  check "folded drag keeps delimiters hidden" (M.revealed_delims dragged = []);
  let typed = M.insert_text dragged "X" in
  eqs "typing replaces the full drag selection" "**abXfghijk**" typed.M.source;
  check "typing keeps the folded layout" (M.revealed_delims typed = []);
  let end_dragged = drag_to 15 in
  eq "folded drag to the trailing margin stops before the hidden closer"
    (Some (4, 13)) (M.selection_range end_dragged)
    (function Some (a, b) -> Printf.sprintf "(%d,%d)" a b | None -> "-");
  let end_typed = M.insert_text end_dragged "X" in
  eqs "typing at the trailing margin preserves the hidden closer"
    "**abX**" end_typed.M.source;
  check "trailing-margin typing keeps the folded layout"
    (M.revealed_delims end_typed = []);
  let start_dragged = drag_to 0 in
  eq "reverse folded drag to the leading margin stops after the hidden opener"
    (Some (2, 4)) (M.selection_range start_dragged)
    (function Some (a, b) -> Printf.sprintf "(%d,%d)" a b | None -> "-");
  let start_typed = M.insert_text start_dragged "X" in
  eqs "reverse typing at the leading margin preserves the hidden opener"
    "**Xcdefghijk**" start_typed.M.source;
  check "leading-margin typing keeps the folded layout"
    (M.revealed_delims start_typed = []);
  let moved = M.apply dragged (M.Caret_move M.Right) in
  check "explicit movement reveals delimiters" (M.revealed_delims moved <> [])

let test_concealed_delimiter_delete () =
  let enter caret =
    M.at_read_hit (M.select (M.create "foo **bold** bar") ~anchor:caret ~focus:caret)
  in
  List.iter (fun intent ->
    let model = Edit_input.handle ~route:Edit_input.no_route ~conduit:Edit_input.no_conduit
        (enter 8) (Edit_input.Delete intent) in
    eqs "line deletion preserves hidden markers" "foo **bold** bar" model.source;
    check "line deletion reveals markers in place" (model.caret = 8 && M.revealed_delims model <> []))
    [Edit_input.Del_line_backward; Edit_input.Del_line_forward];
  let backward = M.delete_backward (enter 7) in
  eqs "backspace deletes the visible letter" "foo **old** bar" backward.M.source;
  eqi "visible-letter backspace caret" 6 backward.M.caret;
  check "visible-letter backspace stays folded" (M.revealed_delims backward = []);
  let backward = M.delete_backward backward in
  eqs "concealed backspace reveals without deleting" "foo **old** bar" backward.M.source;
  eqi "concealed backspace keeps caret" 6 backward.M.caret;
  eqi "concealed backspace shows both delimiters" 2
    (List.length (M.revealed_delims backward));
  let forward = M.delete_forward (enter 9) in
  eqs "forward delete removes the visible letter" "foo **bol** bar" forward.M.source;
  eqi "visible-letter forward caret" 9 forward.M.caret;
  check "visible-letter forward stays folded" (M.revealed_delims forward = []);
  let forward = M.delete_forward forward in
  eqs "concealed forward reveals without deleting" "foo **bol** bar" forward.M.source;
  eqi "concealed forward keeps caret" 9 forward.M.caret;
  eqi "concealed forward shows both delimiters" 2
    (List.length (M.revealed_delims forward));
  let word_backward = M.delete_word_backward (enter 6) in
  eqs "word backspace preserves the hidden opener" "foo **bold** bar" word_backward.M.source;
  eqi "word backspace keeps caret" 6 word_backward.M.caret;
  eqi "word backspace shows both delimiters" 2
    (List.length (M.revealed_delims word_backward));
  let word_forward = M.delete_word_forward (enter 10) in
  eqs "word forward preserves the hidden closer" "foo **bold** bar" word_forward.M.source;
  eqi "word forward keeps caret" 10 word_forward.M.caret;
  eqi "word forward shows both delimiters" 2
    (List.length (M.revealed_delims word_forward))

(* ---------- caret arithmetic / UTF-8 ---------- *)

let test_utf8 () =
  let s = "中文字" in (* 9 bytes, 3 codepoints *)
  eqi "cjk len" 9 (String.length s);
  eqi "next cp" 3 (M.next_off M.Bytes s 0);
  eqi "next cp 2" 6 (M.next_off M.Bytes s 3);
  eqi "prev cp" 6 (M.prev_off M.Bytes s 9);
  eqi "clamp mid" 0 (M.clamp_caret M.Bytes s 1);
  eqi "clamp mid 2" 3 (M.clamp_caret M.Bytes s 5);
  eqi "clamp hi" 9 (M.clamp_caret M.Bytes s 99);
  (* emoji surrogate pair (4 bytes) *)
  let s2 = "a😀b" in
  eqi "emoji next" 5 (M.next_off M.Bytes s2 1);
  eqi "emoji prev" 1 (M.prev_off M.Bytes s2 5);
  eqi "emoji clamp" 1 (M.clamp_caret M.Bytes s2 3);
  (* combining mark cluster: e + U+0301 = "é" (3 bytes) *)
  let s3 = (U.Bytes.e_nfd ^ "x") in
  eqi "combining next" 3 (M.next_off M.Bytes s3 0);
  eqi "combining prev" 0 (M.prev_off M.Bytes s3 3);
  (* ZWJ family emoji *)
  let s4 = (U.Bytes.woman_technologist ^ "x") in
  eqi "zwj next" 11 (M.next_off M.Bytes s4 0);
  eqi "zwj prev" 0 (M.prev_off M.Bytes s4 11);
  eqi "zwj step to x" 12 (M.next_off M.Bytes s4 11);
  (* flag: two regional indicators pair up *)
  let s5 = (U.Bytes.fr_flag ^ "x") in
  eqi "flag next" 8 (M.next_off M.Bytes s5 0);
  eqi "flag prev" 0 (M.prev_off M.Bytes s5 8);
  (* three RIs: first pair clusters, third lone *)
  let s6 = (U.Bytes.fr_flag ^ U.Bytes.us_flag ^ "x") in
  eqi "ri3 prev lands at third" 8 (M.prev_off M.Bytes s6 12)

(* B1: the create sites run under the backend's unit system — Bytes on
   native. Multi-byte text edited in Bytes mode must keep caret,
   insert, and delete on codepoint boundaries (no mid-codepoint caret,
   no invalid-UTF-8 splice). *)
let test_units_multibyte () =
  let m = M.create ~units:M.Bytes U.Bytes.editor_bytes in
  (* byte offsets: 中=0-3, a=3-4, 😀=4-8, b=8-9, 文=9-12 *)
  eqi "mb len" 12 (String.length m.M.source);
  let r1 = M.apply m (M.Caret_move M.Right) in
  eqi "right over 中" 3 r1.M.caret;
  let r2 = M.apply r1 (M.Caret_move M.Right) in
  eqi "right over a" 4 r2.M.caret;
  let r3 = M.apply r2 (M.Caret_move M.Right) in
  eqi "right over emoji" 8 r3.M.caret;
  (* insert at a boundary: valid utf-8, caret lands on next boundary *)
  let mi = M.insert_text r3 "字" in
  eqs "insert at boundary" U.Bytes.editor_inserted mi.M.source;
  eqi "insert caret" 11 mi.caret;
  (* backspace removes the whole inserted codepoint, not one byte *)
  let md = M.delete_backward mi in
  eqs "del restores source" U.Bytes.editor_bytes md.M.source;
  eqi "del caret" 8 md.caret;
  (* a grapheme cluster steps and deletes as one unit *)
  let mz = { (M.create ~units:M.Bytes ("a" ^ U.Bytes.woman_technologist ^ "x")) with M.caret = 1 } in
  let mz' = M.apply mz (M.Caret_move M.Right) in
  eqi "zwj cluster one step" 12 mz'.caret;
  let mz'' = M.delete_forward mz in
  eqs "fwd del drops cluster" "ax" mz''.M.source;
  (* Devanagari spacing marks are not internal caret stops. *)
  let md = { (M.create ~units:M.Bytes ("A" ^ U.Bytes.ki ^ "B")) with M.caret = 8 } in
  let md = M.apply md (M.Caret_move M.Left) in
  let md = M.apply md (M.Caret_move M.Left) in
  eqi "devanagari cluster one caret step" 1 md.M.caret;
  let md = M.insert_text md "X" in
  eqs "insert before devanagari cluster" ("AX" ^ U.Bytes.ki ^ "B") md.M.source

let test_caret_moves () =
  let m = M.create "中a文" in (* bytes: 中=0-3, a=3-4, 文=4-7 *)
  let m = { m with M.caret = 7 } in
  let m' = M.apply m (M.Caret_move M.Left) in
  eqi "left over cjk" 4 m'.caret;
  let m'' = M.apply m' (M.Caret_move M.Left) in
  eqi "left to ascii" 3 m''.caret;
  let m3 = M.apply m'' (M.Caret_move M.Left) in
  eqi "left to 0" 0 m3.caret;
  let m4 = M.apply m3 (M.Caret_move M.Right) in
  eqi "right over cjk" 3 m4.caret;
  (* selection extend *)
  let m5 = M.apply m4 (M.Select_move M.Right) in
  check "extend sets anchor" (m5.M.anchor = Some 3 && m5.caret = 4);
  let m6 = M.apply m5 (M.Caret_move M.Left) in
  check "left collapses sel to lo" (m6.M.caret = 3 && m6.anchor = None);
  (* shift+arrow with an active selection steps the focus, not collapse *)
  let m6b = M.apply m5 (M.Select_move M.Left) in
  check "shift-left shrinks sel" (m6b.caret = 3 && m6b.M.anchor = Some 3);
  (* home/end over '\n' lines *)
  let ml = M.create "aa\nbb\ncc" in
  let ml = { ml with M.caret = 5 } in (* inside "bb" *)
  let mh = M.apply ml (M.Caret_move M.Home) in
  eqi "home to line start" 3 mh.caret;
  let me = M.apply ml (M.Caret_move M.End) in
  eqi "end to line end" 5 me.caret;
  check "not first line" (not (M.first_line ml));
  check "not last line" (not (M.last_line ml));
  check "first line" (M.first_line { ml with caret = 1 });
  check "last line" (M.last_line { ml with caret = 8 });
  (* host-fed wrapped lines override the default split *)
  let mw = M.set_lines (M.create "abcdef") [ (0, 3); (3, 6) ] in
  let mwh = M.apply { mw with M.caret = 5 } (M.Caret_move M.Home) in
  eqi "wrapped home" 3 mwh.caret

(* ---------- deletes ---------- *)

let test_deletes () =
  (* atomic boundary: caret right after [[x]] removes the whole run *)
  let m = { (M.create "a [[x]] b") with M.caret = 7 } in
  let m = M.delete_backward m in
  eqs "atomic del source" "a  b" m.M.source;
  eqi "atomic del caret" 2 m.caret;
  (* delete-forward at the run's left edge also removes the unit *)
  let m2 = { (M.create "a [[x]] b") with M.caret = 2 } in
  let m2 = M.delete_forward m2 in
  eqs "atomic fwd del" "a  b" m2.M.source;
  eqi "atomic fwd caret" 2 m2.caret;
  (* inside an atomic run the edit is raw: one codepoint *)
  let m3 = { (M.create "a [[xy]] b") with M.caret = 6 } in
  let m3 = M.delete_backward m3 in
  eqs "inside atomic del" "a [[x]] b" m3.M.source;
  (* char delete over multibyte *)
  let m4 = { (M.create "中a") with M.caret = 3 } in
  let m4 = M.delete_backward m4 in
  eqs "cjk backspace" "a" m4.M.source;
  eqi "cjk backspace caret" 0 m4.caret;
  (* emoji cluster backspace *)
  let m5 = { (M.create "a😀b") with M.caret = 5 } in
  let m5 = M.delete_backward m5 in
  eqs "emoji backspace" "ab" m5.M.source;
  (* combining char backspace removes base+mark *)
  let m6 = { (M.create (U.Bytes.e_nfd ^ "x")) with M.caret = 3 } in
  let m6 = M.delete_backward m6 in
  eqs "combining backspace" "x" m6.M.source;
  List.iter (fun (text, backward, forward) ->
    let m = M.create ("A" ^ text ^ "B") in
    eqs ("backspace " ^ text) backward
      (M.delete_backward { m with caret = 1 + String.length text }).source;
    eqs ("delete " ^ text) forward (M.delete_forward { m with caret = 1 }).source)
    [ U.Bytes.jamo_han, "AB", "AB"; ("X" ^ U.Bytes.zwj ^ "Y"), ("AX" ^ U.Bytes.zwj ^ "B"), "AYB"; U.Bytes.ki, "AकB", "AिB" ];
  (* word delete *)
  let m7 = { (M.create "foo bar baz") with M.caret = 11 } in
  let m7 = M.delete_word_backward m7 in
  eqs "word backspace" "foo bar " m7.M.source;
  (* selection across run boundaries *)
  let m8 = M.select (M.create "ab **cd** ef") ~anchor:1 ~focus:9 in
  let m8 = M.delete_backward m8 in
  eqs "sel del across runs" "a ef" m8.M.source;
  eqi "sel del caret" 1 m8.caret;
  check "sel cleared" (m8.M.anchor = None);
  (* backspace at 0 is a no-op (Merge_prev is the keymap's call) *)
  let m9 = { (M.create "x") with M.caret = 0 } in
  check "del at 0 noop" (M.delete_backward m9 == m9)

(* ---------- insert / keymap / composition ---------- *)

let test_insert_keymap () =
  let m = M.create "ac" in
  let m = { m with M.caret = 1 } in
  let m = M.insert_text m "中" in
  eqs "insert" "a中c" m.M.source;
  eqi "insert caret" 4 m.caret;
  (* Enter -> SplitBlock routed, buffer untouched *)
  let (m2, a2) = M.handle_key m (M.key_ev "Enter") in
  check "enter is SplitBlock" (a2 = M.SplitBlock && m2 == m);
  let (_, a3) = M.handle_key m (M.key_ev ~shift:true "Enter") in
  check "shift-enter passes" (a3 = M.Pass);
  (* backspace at 0 -> Merge_prev *)
  let m4 = { (M.create "x") with M.caret = 0 } in
  let (_, a4) = M.handle_key m4 (M.key_ev "Backspace") in
  check "bs at 0 is Merge_prev" (a4 = M.Merge_prev);
  (* shift+arrow selects *)
  let m5 = { (M.create "abc") with M.caret = 0 } in
  let (m5, a5) = M.handle_key m5 (M.key_ev ~shift:true "ArrowRight") in
  check "shift-right selects" (a5 = M.Select_move M.Right && m5.caret = 1
                             && m5.M.anchor = Some 0);
  (* backspace over selection -> D_selection *)
  let (_, a6) = M.handle_key m5 (M.key_ev "Backspace") in
  check "sel bs" (a6 = M.Delete M.D_selection);
  let m5' = M.apply m5 (M.Delete M.D_selection) in
  eqs "sel applied" "bc" m5'.M.source;
  (* cmd+a selects all *)
  let (_, a7) = M.handle_key m (M.key_ev ~meta:true "a") in
  check "cmd-a" (a7 = M.Select_all);
  (* alt+backspace -> word delete *)
  let (_, a8) = M.handle_key m (M.key_ev ~alt:true "Backspace") in
  check "alt-bs word" (a8 = M.Delete M.D_word_backward)

let test_composition () =
  let m = M.create "ac" in
  let m = M.composition_begin m 1 in
  check "composing" (M.composing m);
  eq "comp range" (Some (1, 1)) (M.composition_range m)
    (function Some (a, b) -> Printf.sprintf "(%d,%d)" a b | None -> "-");
  let m = M.composition_update m ~text:"abcdef" in
  eq "comp range grown" (Some (1, 7)) (M.composition_range m)
    (function Some (a, b) -> Printf.sprintf "(%d,%d)" a b | None -> "-");
  (* keys pass through while composing *)
  let (_, a) = M.handle_key m (M.key_ev "Backspace") in
  check "composing passes keys" (a = M.Pass);
  let m = M.composition_commit m "中文" in
  check "comp cleared" (not (M.composing m));
  eqs "comp commit text" "a中文c" m.M.source;
  eqi "comp caret" 7 m.caret;
  (* cancel leaves the buffer alone *)
  let m2 = M.composition_cancel (M.composition_begin (M.create "z") 0) in
  check "comp cancel" (not (M.composing m2) && m2.M.source = "z")

(* ---------- shape ---------- *)

let test_shape () =
  let m = M.create "a **b** c" in
  let s0 = M.shape m in
  (* caret moves don't change shape *)
  eqs "shape stable on caret" s0 (M.shape { m with M.caret = 6 });
  (* typing inside a plain run keeps the splitting *)
  let m2 = M.insert_text { m with M.caret = 1 } "x" in
  eqs "shape stable on inner edit" s0 (M.shape m2);
  (* an edit that re-splits changes it *)
  let m3 = M.insert_text { m with M.caret = 0 } "*" in
  check "shape changes on resplit" (M.shape m3 <> s0);
  let m4 = M.set_source m "a [[x]] c" in
  check "shape changes on atomic" (M.shape m4 <> s0)

let test_set_markup_collapsed_caret () =
  let uuid = "123e4567-e89b-42d3-a456-426614174000" in
  let source = "before [[" ^ uuid ^ "]] after" in
  let atomic_end = String.length ("before [[" ^ uuid ^ "]]") in
  let inside = atomic_end - 3 in
  let model = M.select (M.create ~markup:false source) ~anchor:inside ~focus:inside in
  let converted = M.set_markup model true in
  eqi "markup conversion snaps a collapsed caret out of the reference"
    atomic_end converted.M.caret;
  let module D = Block_document in
  let range = D.Selection.main (D.State.selection converted.document) in
  eqi "markup conversion updates the document caret" atomic_end (D.Range.head range);
  check "markup conversion does not select the reference"
    (not (M.has_selection converted))

let test_source_replacement () =
  let before = "prefix short suffix" in
  let after = "prefix canonical title suffix" in
  let m =
    M.select (M.create before) ~anchor:2
      ~focus:(String.length before - 3)
    |> fun m -> M.set_source m after
  in
  eqi "source replacement retains suffix-relative caret"
    (String.length after - 3) m.M.caret;
  eq "source replacement retains prefix-relative anchor"
    (Some 2) m.M.anchor
    (function Some x -> string_of_int x | None -> "none")

let test_double_click () =
  List.iter
    (fun (source, offset, clicks, expected) ->
      let m = Edit_input.handle ~route:Edit_input.no_route
          ~conduit:Edit_input.no_conduit (M.create source)
          (Edit_input.Dblclick (offset, clicks)) in
      check (Printf.sprintf "double click %S at %d" source offset)
        (M.selection_range m = expected))
    [ "one two", 0, 2, Some (0, 3)
    ; "one two", 3, 2, Some (3, 4)
    ; "one two", 4, 2, Some (4, 7)
    ; "one two", 7, 2, Some (4, 7)
    ; "one.two", 3, 2, Some (3, 4)
    ; "one  two", 4, 2, Some (3, 5)
    ; "", 0, 2, None
    ; "中文 word", 7, 2, Some (7, 11)
    ; "西湖，Logseq", 6, 2, Some (6, 9)
    ; "西湖Logseq", 6, 2, Some (6, 12)
    ; "湖👩‍💻Logseq", 7, 2, Some (3, 14)
    ; "湖é", 4, 2, Some (3, 6)
    ; "one two", 4, 3, Some (0, 7)
    ]

let test_document_transactions units prefix emoji word =
  let check_document label (model : M.t) anchor head =
    let module D = Block_document in
    let range = D.Selection.main (D.State.selection model.document) in
    check (label ^ " CodeMirror selection")
      (D.Range.anchor range = anchor && D.Range.head range = head);
    eqs (label ^ " CodeMirror document") model.source
      (D.decode units (D.State.doc model.document))
  in
  let source = prefix ^ emoji ^ word ^ "\r\nend" in
  let first = String.length prefix in
  let last = first + String.length emoji in
  let selected = M.select (M.create ~units source) ~anchor:last ~focus:first in
  check_document "reversed selection" selected 3 1;
  check "UTF-16 start and end map to host offsets"
    (M.offset_of_utf16 selected 1 = Some first && M.offset_of_utf16 selected 3 = Some last);
  check "partial surrogate and out-of-range offsets are rejected"
    (List.for_all (fun pos -> M.offset_of_utf16 selected pos = None) [-1; 2; 999]);
  let marked = M.composition_update (M.composition_begin selected first) ~text:word in
  check_document "preedit" marked 3 1;
  eqs "preview does not change the committed document" source marked.source;
  eqs "preedit replaces only the selection for display" (prefix ^ word ^ word ^ "\r\nend")
    (M.display_model marked).source;
  let cancelled = M.composition_cancel marked in
  check "cancel restores reversed selection"
    (cancelled.anchor = Some last && cancelled.caret = first && cancelled.source = source);
  let same = M.insert_text cancelled emoji in
  check_document "identical replacement" same 3 3;
  check "identical replacement collapses selection after the emoji"
    (same.source = source && same.caret = last && not (M.has_selection same));
  let committed = M.composition_commit marked "X" in
  check_document "commit" committed 2 2;
  eqs "composition replaces exactly the selected scalar" (prefix ^ "X" ^ word ^ "\r\nend") committed.source;
  let moved = M.move same M.Right ~extend:true in
  check_document "move" moved 3 4;
  check_document "clear" (M.apply moved M.Clear_selection) 4 4;
  let edited = M.insert_text moved "[[ref]]" in
  eqs "edit after selection movement" (prefix ^ emoji ^ "[[ref]]\r\nend") edited.source;
  let deleted = M.delete_backward edited in
  check_document "delete reference" deleted 3 3;
  eqs "reference backspace preserves Unicode and CRLF" (prefix ^ emoji ^ "\r\nend") deleted.source;
  let updated = M.set_source deleted (word ^ emoji ^ "\r\nend") in
  check_document "external update" updated 3 3;
  eqs "edit after external replacement uses updated document"
    (word ^ emoji ^ "X\r\nend") (M.insert_text updated "X").source;
  eqs "prior snapshot remains reusable" (prefix ^ "Y" ^ word ^ "\r\nend")
    (M.insert_text selected "Y").source

let test_unicode_sequences () =
  let open Unicode_edits in
  let exercise units convert index seed =
    let model = ref (M.create ~units "") in
    let mode = match units with M.Bytes -> "bytes" | M.U16 -> "UTF-16" in
    let target = "Run node deps/ui/_build/default/test/ui_test/test/test_main.js (Edit_model "
                 ^ mode ^ "), failing prefix" in
    run ~target ~seed ~steps:64 (fun first last replacement expected caret ->
        let lo = index first and hi = index last in
        let selected = M.select !model ~anchor:hi ~focus:lo in
        let range = if lo = hi then None else Some (lo, hi) in
        if M.selection_range selected <> range then failwith "selection";
        model := M.insert_text selected (convert replacement);
        if !model.source <> convert expected then failwith "source";
        if !model.caret <> index caret || M.has_selection !model then failwith "caret")
  in
  for seed = 0 to 15 do
    exercise M.Bytes Fun.id (fun p -> p.bytes) seed;
    exercise M.U16 (fun s -> Ui_text.of_utf8 s |> Ui_text.to_string) (fun p -> p.units) seed
  done

let test_block_commands units emoji =
  let module C = Codemirror_ml_state in
  let updates = ref 0 in
  let observer = C.Facet.of_ C.Editor_state.transaction_extender
      (fun _ -> incr updates; None) in
  let observe (m : M.t) =
    let effects = [C.State_effect.of_ C.State_effect.append_config observer] in
    let tr = C.Editor_state.update m.document [C.Transaction.spec ~effects ()] in
    { m with document = C.Transaction.state tr } in
  let run id m =
    updates := 0;
    let result = M.run_command id m in
    check (id ^ " single transaction") (!updates = 1);
    eqs (id ^ " projection") result.source
      (Block_document.decode units (C.Editor_state.doc result.document));
    result in
  let select text a b = observe (M.select (M.create ~units text) ~anchor:a ~focus:b) in
  List.iter (fun (id, mark) ->
    let width = String.length mark in
    let point = run id (select emoji (String.length emoji) (String.length emoji)) in
    eqs (id ^ " empty") (emoji ^ mark ^ mark) point.source;
    check (id ^ " inside") (point.caret = String.length emoji + width);
    eqs (id ^ " toggle off") emoji (run id point).source;
    let plain = "a\t" ^ emoji ^ "\nb" in
    let wrapped = run id (select plain (String.length plain - 1) 1) in
    eqs (id ^ " reversed selection") ("a\t" ^ mark ^ emoji ^ mark ^ "\nb") wrapped.source;
    check (id ^ " after selection") (wrapped.caret = String.length wrapped.source - 2);
    let lo = 2 + width in
    let unwrapped = run id (M.select wrapped ~anchor:lo ~focus:(lo + String.length emoji)) in
    eqs (id ^ " unwrap") plain unwrapped.source;
    check (id ^ " select unwrapped") (unwrapped.anchor = Some 2 && unwrapped.caret = 2 + String.length emoji);
    let blank = run id (select "a  b" 1 3) in
    eqs (id ^ " blank") ("a" ^ mark ^ "  " ^ mark ^ "b") blank.source;
    check (id ^ " blank selection") (blank.anchor = Some (1 + width) && blank.caret = 3 + width);
    let source = M.set_markup point false in
    check (id ^ " unavailable in source") (M.run_command id source == source);
    eqs (id ^ " restore extension") emoji (run id (M.set_markup source true)).source;
    let ime = M.composition_begin point point.caret in
    check (id ^ " preedit") (M.run_command id ime == ime))
    ["editor/bold", "**"; "editor/italics", "*"; "editor/highlight", "=="; "editor/strike-through", "~~"];
  let literal = M.create ~units ~markup:false "x" in
  check "source has no Logseq commands" (C.Editor_state.facet literal.document Block_commands.commands = []);
  check "source has no Logseq shortcuts"
    (List.for_all (fun (key, shift) -> Block_commands.shortcut literal.document ~shift key = None)
       ["b", false; "i", false; "s", true; "h", true; "enter", false]);
  let rich = M.set_markup literal true in
  let removed = M.set_markup rich false in
  let enabled m = let state = m.M.document in
    [ Option.is_some (Block_completion.get state); Option.is_some (Block_pairs.get state)
    ; Option.is_some (Block_links.get state); Option.is_some (Block_macros.get state)
    ; Block_syntax.runs state "**a**" <> Edit_runs.literal_runs "**a**" ] in
  check "rich compartment installs all block features" (List.for_all Fun.id (enabled rich));
  check "source removes all block features" (not (List.exists Fun.id (enabled removed)));
  check "source ignores stale completion" (M.complete removed 0 1 "y" ~back:0 == removed);
  let trigger = emoji ^ "/cloze" in
  let m = select trigger 0 0 in
  updates := 0;
  let m = M.complete m (String.length emoji) (String.length trigger) "{{cloze }}" ~back:2 in
  check "macro and caret in one transaction"
    (!updates = 1 && m.source = emoji ^ "{{cloze }}" && m.caret = String.length m.source - 2);
  let m = select ("[[" ^ emoji) (2 + String.length emoji) 2 in
  updates := 0;
  let m = M.close_reference m 2 in
  check "bracket completion keeps reverse selection in one transaction"
    (!updates = 1 && m.anchor = Some (2 + String.length emoji) && m.caret = 2
     && m.source = "[[" ^ emoji ^ "]]" && M.close_reference m 2 == m);
  let preedit = M.composition_begin (select emoji 0 (String.length emoji)) 0 in
  check "a typed opener cannot commit preedit"
    (M.type_text ~popup:false preedit "[" == preedit);
  let pair = run "[" (select emoji 0 (String.length emoji)) in
  eqs "pair keeps emoji" ("[" ^ emoji ^ "]") pair.source;
  let link = run "editor/insert-link" (select emoji 0 (String.length emoji)) in
  eqs "link keeps emoji" ("[" ^ emoji ^ "]()") link.source;
  eqs "clear" "" (run "editor/clear-block" link).source

let run () =
  check "commas and escaped parentheses in macro links preserve argument boundaries"
    (Macro_syntax.macro_arguments {|[x](a,b), [y](a(b,c)d), [z](a\),b), next|}
     = ["[x](a,b)"; "[y](a(b,c)d)"; {|[z](a\),b)|}; "next"]);
  test_block_commands M.Bytes "🦉";
  test_block_commands M.U16 {js|🦉|js};
  test_unicode_sequences ();
  test_set_markup_collapsed_caret ();
  test_document_transactions M.Bytes "中" "🦉" "文";
  test_document_transactions M.U16 {js|中|js} {js|🦉|js} {js|文|js};
  let trailing = "a" ^ Js.String.slice ~start:1 {js|🦉|js} in
  check "a lone low surrogate does not consume the previous character"
    (M.prev_cp M.U16 trailing 2 = 1 && M.clamp_caret M.U16 trailing 1 = 1);
  let lone = Js.String.fromCharCode 0xd800 ^ "x" in
  let label = M.select (M.create ~units:M.U16 lone) ~anchor:0 ~focus:2 in
  eqs "keep unpaired UTF-16 in a link label" ("[" ^ lone ^ "]()")
    (M.run_command "editor/insert-link" label).source;
  check "a lone high surrogate does not consume the next character"
    (M.cp_len M.U16 lone 0 = 1 && M.decode_cp M.U16 lone 0 = Char.code lone.[0]);
  test_source_replacement ();
  test_double_click ();
  test_byte_exact ();
  test_run_kinds ();
  test_multiline_runs "中文🦉" "西湖";
  test_multiline_runs {js|中文🦉|js} {js|西湖|js};
  test_rendered_copy ();
  test_page_alias_autocomplete_range ();
  test_reveal ();
  test_folded_pointer_drag ();
  test_concealed_delimiter_delete ();
  test_utf8 ();
  test_units_multibyte ();
  test_caret_moves ();
  test_deletes ();
  test_insert_keymap ();
  test_composition ();
  test_shape ()
