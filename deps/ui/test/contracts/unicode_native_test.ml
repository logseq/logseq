let repeat count text = String.concat "" (List.init count (fun _ -> text))

let () =
  let cases =
    [ "bmp truncation", "abcdef", 3, "abc"
    ; "surrogate pairs fit exactly", repeat 25 "😀", 48, repeat 24 "😀"
    ; "combining mark and astral fit", "é𠮷끝", 4, "é𠮷"
    ; "supplementary character after RTL", "אב𠮷", 3, "אב"
    ; "emoji sequence at budget", "👩🏽‍💻ไทย", 7, "👩🏽‍💻"
    ; "flag after decomposed Hangul", "가🇺🇳x", 6, "가🇺🇳"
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
