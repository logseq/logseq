(* Local sorting follows Moji. Persisted lookups must follow the Node worker. *)
let () =
  let title = Unicode_samples.uppercase_ecole_nfd in
  assert (Moji.Utf16.to_js_string (Cli_text.title_sort_key title) = Unicode_samples.ecole);
  assert (Cli_text.lookup_name (" " ^ title ^ " ") = Unicode_samples.ecole);
  let mixed = Unicode_samples.case_input in
  let key = Unicode_samples.case_output in
  assert (Moji.Utf16.to_js_string (Cli_text.title_sort_key mixed) = key);
  assert (Cli_text.lookup_name mixed = key);
  let recent = Js.String.fromCharCode 0x1c89 in
  assert (Cli_text.lookup_name recent = Js.String.toLowerCase recent);
  let raw = Js.String.fromCharCode 0xd800 in
  assert (Ui_unicode.utf16_units raw = [|0xd800|]);
  assert (Ui_unicode.truncate_utf16 raw (Ui_unicode.utf16_budget 1) = Js.String.fromCharCode 0xfffd);
  assert (Unicode.truncate_utf8 ~max_bytes:3 raw = raw);
  let padded = {js|　|js} ^ mixed ^ {js| |js} in
  assert (Cli_text.lookup_name (Unicode.trim padded) = key);
  assert (Cli_text.lookup_name ("\t" ^ mixed ^ "\n") = key)
