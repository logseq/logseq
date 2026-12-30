(* Plain OCaml literals here are packed UTF-8 on both targets. Convert only at
   the host boundary, just like an embedded dictionary or imported file. *)
module Samples = Unicode_samples.Bytes

let host raw = Ui_text.of_utf8 raw |> Ui_text.to_string
let check label condition = if not condition then failwith label

let check_stream raw =
  let module D = Moji.Utf8.Decoder in
  let len = String.length raw in
  for cut = 0 to len do
    let decoder = D.create () in
    let feed off n =
      D.feed decoder (Bytes.of_string (String.sub raw off n)) |> Result.get_ok
    in
    let first = feed 0 cut in
    let last = feed cut (len - cut) in
    check "stream finish" (D.finish decoder = Ok ());
    check "stream split" (Ui_text.to_string (Moji.append first last) = host raw)
  done

(* Each element is one scalar paired with its known UTF-16 width. Build
   expected prefixes independently of the production offset converters. *)
let check_scalars scalars =
  let raw = String.concat "" (List.map fst scalars) in
  let text = host raw in
  let source = Gp_utf8.encode text in
  let n = String.length raw in
  check "worker payload" (Unicode.decode_utf8 raw = text);
  check "wire bytes" (Unicode.utf8_length text = n);
  check "exact round trip" (Moji.Utf8.encode (Ui_text.of_string_lossy text) = Bytes.of_string raw);
  let check_cut prefix budget =
    check "worker unit budget"
      (Unicode.truncate_utf8 ~max_bytes:max_int ~max_units:budget text = prefix);
    check "UI unit budget" (Ui_unicode.truncate_utf16 text (Ui_unicode.utf16_budget budget) = prefix)
  in
  let rec loop prefix start units = function
    | [] ->
        check_cut text units;
        check "full byte budget" (Unicode.truncate_utf8 ~max_bytes:n text = text);
        check "unit count" (Ui_text.utf16_length text = units && Unicode.js_length text = units)
    | (scalar, width) :: rest ->
        let stop = start + String.length scalar in
        check "Mldoc byte span" (Gp_utf8.slice source start ~end_:stop () = host scalar);
        for budget = start to stop - 1 do
          check "worker byte budget" (Unicode.truncate_utf8 ~max_bytes:budget text = prefix)
        done;
        for budget = units to units + width - 1 do check_cut prefix budget done;
        loop (prefix ^ host scalar) stop (units + width) rest
  in
  loop "" 0 0 scalars;
  check_stream raw;
  Printf.printf "%S %d units\n"
    (Bytes.to_string (Moji.Utf8.encode (Ui_text.of_string_lossy text))) (Unicode.js_length text)

let () =
  let corpus =
    [ "A", 1; "中", 1; "😀", 2; "e", 1; "́", 1; "👩", 2; "‍", 1; "💻", 2;
      "🇨", 2; "🇳", 2; "ᄒ", 1; "ᅡ", 1; "ᆫ", 1; "क", 1; "ि", 1; "İ", 1;
      Samples.yosh, 2; "𝄞", 2; "👍", 2; "🏽", 2; "❤", 1; "️", 1; "ก", 1; "้", 1;
      "ש", 1; "ׁ", 1; "م", 1; "َ", 1; "्", 1; "ष", 1; "𐐀", 2;
      "ß", 1; "Σ", 1; "ς", 1; "Â", 1; "£", 1; "\239\187\191", 1; "\000", 1 ]
  in
  check_scalars [];
  check_scalars corpus;
  List.iter (fun a -> List.iter (fun b -> check_scalars [a; b]) corpus) corpus;
  let stream = Moji.Utf8.Decoder.create () in
  let first = Moji.Utf8.Decoder.feed stream (Bytes.of_string "中\240\159") in
  check "completed stream prefix" (Ui_text.to_string (Result.get_ok first) = host "中");
  check "incomplete stream" (Result.is_error (Moji.Utf8.Decoder.finish stream));
  check "surrogate encoded in UTF-8" (Result.is_error (Moji.Utf8.decode (Bytes.of_string "\237\160\128")));
  check "unpaired high surrogate" (Result.is_error (Moji.Utf16.of_units [|0xd83d; 120|]));
  let b = Buffer.create 8 and pos = ref 0 in
  Ui_unicode.add_json_escape b "d83d\\ude00x" pos Exit;
  check "escaped pair and following character" (!pos = 10 && Buffer.contents b = host "😀");
  check "expanded lowercase maps to source" (Unicode.lowercase_source_range (host "İx") (1, 2) = (0, 1));
  let project = Unicode.lowercase_source_range (host Samples.grin_dotted_i_x) in
  check "partial expansion after emoji" (project (3, 4) = (2, 3));
  check "position after expansion" (project (4, 5) = (3, 4));
  check "identifier NFC" (Unicode.nfc (host Samples.e_nfd) = host Samples.e_nfc);
  check "no implicit normalization" (host Samples.e_nfd <> host Samples.e_nfc)

let invalid f = match f () with
  | exception Invalid_argument _ -> true
  | _ -> false

let () =
  let raw = Samples.pound_han ^ "😀\000" in
  check "decode packed bytes once" (Unicode.decode_utf8 raw = host raw);
  let source = Gp_utf8.encode (host Samples.han_grin) in
  check "clamp span" (Gp_utf8.slice source (-1) ~end_:100 () = host Samples.han_grin);
  check "reversed span" (Gp_utf8.slice source 3 ~end_:0 () = "");
  List.iter (fun i ->
      check "invalid byte start" (invalid (fun () -> Gp_utf8.slice source i ()));
      check "invalid byte stop" (invalid (fun () -> Gp_utf8.slice source 0 ~end_:i ())))
    [1; 2; 4; 5; 6];
  List.iter (fun raw ->
      check "reject malformed wire data" (invalid (fun () -> Unicode.decode_utf8 raw)))
    ["\128"; "\192\128"; "\237\160\128"; "\240\159"; "\244\144\128\128"];
  List.iter (fun raw ->
      let buf = Buffer.create 8 in
      let rejected = match Ui_unicode.add_json_escape buf raw (ref 0) Exit with
        | exception Exit -> true | () -> false in
      check "reject invalid escape without partial output" (rejected && Buffer.length buf = 0))
    ["d800"; "dc00"; "d800\\u0041"; "da00\\ud8"; "00gz"];
  List.iter (fun (raw, width) ->
      let cluster = host raw in
      let clip n = Ui_unicode.truncate_utf16 ~preserve_graphemes:true ("X" ^ cluster ^ "!") (Ui_unicode.utf16_budget n) in
      for limit = 1 to width do check "never split display cluster" (clip limit = "X") done;
      check "exact cluster fit" (clip (width + 1) = "X" ^ cluster))
    ["😀", 2; Samples.e_nfd, 2; Samples.woman_technologist, 5; Samples.cn_flag, 4; Samples.jamo_han, 3; Samples.ki, 2]

let () =
  List.iter (fun (input, expected) ->
      check "drop one leading host space" (Ui_unicode.drop_js_whitespace (host input) = host expected))
    ["", ""; "😀", "😀"; "　😀", "😀"; "  中", " 中"; " " ^ Samples.e_nfd, Samples.e_nfd];
  check "negative display budget" (invalid (fun () -> Ui_unicode.utf16_budget (-1)))

let edits seed =
  let open Unicode_edits in
  let current = ref "" in
  run ~target:"python3 scripts/unicode/test.py" ~seed ~steps:Cases.steps
    (fun first last replacement expected caret ->
      let text = !current in
      let source = Gp_utf8.encode text in
      let insert = host replacement in
      let before = Gp_utf8.slice source 0 ~end_:first.bytes () in
      let after = Gp_utf8.slice source last.bytes () in
      check "selected range"
        (Gp_utf8.slice source first.bytes ~end_:last.bytes () =
         Unicode.js_sub text first.units last.units);
      current := before ^ insert ^ after;
      let revised = Ui_text.of_string_lossy !current in
      check "exact edited text" (Moji.Utf8.encode revised = Bytes.of_string expected);
      check "UTF-16 splice"
        (Unicode.js_sub text 0 first.units ^ insert ^
         Unicode.js_sub text last.units (Unicode.js_length text) = !current);
      let open Moji in
      let byte = offset_of_int Bytes caret.bytes |> Result.get_ok in
      let unit = offset_of_int Units caret.units |> Result.get_ok in
      check "UTF-8 to UTF-16 caret" (convert ~src:Bytes ~dst:Units revised byte = Ok unit);
      check "UTF-16 to UTF-8 caret" (convert ~src:Units ~dst:Bytes revised unit = Ok byte));
  Printf.printf "seed=%d %S\n" seed (Bytes.to_string (Moji.Utf8.encode (Ui_text.of_string_lossy !current)))

let () = List.iter edits Cases.seeds
