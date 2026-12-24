let repeat count text = String.concat "" (List.init count (fun _ -> text))

let () =
  let cases =
    [ "bmp truncation", "abcdef", 3, "abc"
    ; "surrogate pairs fit exactly", repeat 25 "😀", 48, repeat 24 "😀"
    ; "astral scalar is not split", repeat 47 "a" ^ "😀", 48, repeat 47 "a" ]
  in
  List.iter
    (fun (name, input, budget, expected) ->
      let actual = Ui_unicode.truncate_utf16 input budget in
      if actual <> expected then
        failwith (Printf.sprintf "%s: expected %S, got %S" name expected actual))
    cases;
  print_endline "PASS unicode native UTF-16 truncation"
