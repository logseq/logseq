(* Local sorting follows Moji. Persisted lookups must follow the Node worker. *)
let () =
  let title = {js|École|js} in
  assert (Moji.Utf16.to_js_string (Cli_text.title_sort_key title) = {js|école|js});
  assert (Cli_text.lookup_name (" " ^ title ^ " ") = {js|école|js});
  let recent = Js.String.fromCharCode 0x1c89 in
  assert (Cli_text.lookup_name recent = Js.String.toLowerCase recent);
  let raw = Js.String.fromCharCode 0xd800 in
  assert (Ui_unicode.utf16_units raw = [|0xd800|]);
  assert (Ui_unicode.truncate_utf16 raw (Ui_unicode.utf16_budget 1) = Js.String.fromCharCode 0xfffd);
  assert (Worker_text.truncate_utf8 ~max_bytes:3 raw = raw)
