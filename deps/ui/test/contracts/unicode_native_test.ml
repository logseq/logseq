module U = Unicode_samples

let repeat count text = String.concat "" (List.init count (fun _ -> text))

let () =
  let cases =
    [ "bmp truncation", "abcdef", 3, "abc"
    ; "surrogate pairs fit exactly", repeat 25 "😀", 48, repeat 24 "😀"
    ; "combining mark and astral fit", (U.e_nfd ^ U.yosh ^ "끝"), 4, (U.e_nfd ^ U.yosh)
    ; "supplementary character after RTL", (U.aleph ^ "ב" ^ U.yosh), 3, (U.aleph ^ "ב")
    ; "emoji sequence at budget", (U.woman_technologist_medium ^ U.thai), 7, U.woman_technologist_medium
    ; "flag after decomposed Hangul", (U.jamo ^ U.un_flag ^ "x"), 6, (U.jamo ^ U.un_flag)
    ; "astral scalar is not split", repeat 47 "a" ^ "😀", 48, repeat 47 "a" ]
  in
  List.iter
    (fun (name, input, budget, expected) ->
      let actual = Ui_unicode.truncate_utf16 input (Ui_unicode.utf16_budget budget) in
      if actual <> expected then
        failwith (Printf.sprintf "%s: expected %S, got %S" name expected actual))
    cases;
  if Ui_unicode.trim_left_js_whitespace "\194\160- x" <> "- x" then
    failwith "native trim_left_js_whitespace missed NBSP";
  if Ui_unicode.drop_js_whitespace "\227\128\128x" <> "x" then
    failwith "native drop_js_whitespace missed ideographic space";
  print_endline "PASS unicode native UTF-16 truncation"
