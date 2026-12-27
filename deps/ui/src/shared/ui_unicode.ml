let name_key s =
  Ui_text.of_string_lossy s |> Moji.Case.lowercase
  |> Moji.Normalize.apply NFC |> Ui_text.to_string

let trim_js_whitespace s =
  Ui_text.of_string_lossy s |> Moji.Space.trim Ecmascript |> Ui_text.to_string

let page_name_key s =
  let s = trim_js_whitespace s in
  let first = ref 0 and last = ref (String.length s) in
  while !first < !last && s.[!first] = '/' do incr first done;
  while !last > !first && s.[!last - 1] = '/' do decr last done;
  name_key (String.sub s !first (!last - !first))

let utf16_units = Ui_text.utf16_units

let utf16_budget limit =
  match Moji.length_of_int Units limit with
  | Ok n -> n
  | Error _ -> invalid_arg "Ui_unicode.truncate_utf16"

let truncate_utf16 ?(preserve_graphemes = false) s max_units =
  Ui_text.of_string_lossy s
  |> Moji.truncate ~preserve_graphemes ~max_units
  |> Ui_text.to_string

let trim_left_js_whitespace s =
  Ui_text.of_string_lossy s |> Moji.Space.trim ~side:`Left Ecmascript |> Ui_text.to_string

let drop_js_whitespace s =
  (* String.sub consumes the offset in the original host string. *)
  let width = Moji.offset_to_int ((Ui_text.leading_space_end [@alert "-unicode_unit"]) s) in
  if width = 0 then s else String.sub s width (String.length s - width)

let add_scalar buffer codepoint =
  Uchar.of_int codepoint |> Moji.of_scalar |> Ui_text.to_string |> Buffer.add_string buffer

(* The cursor starts on the first hex digit and ends after the complete scalar. *)
let add_json_escape buf s pos error =
  let read () =
    if !pos + 4 > String.length s then raise error;
    let code = ref 0 in
    for _ = 1 to 4 do
      let digit = match s.[!pos] with
        | '0' .. '9' as c -> Char.code c - Char.code '0'
        | 'a' .. 'f' as c -> Char.code c - Char.code 'a' + 10
        | 'A' .. 'F' as c -> Char.code c - Char.code 'A' + 10
        | _ -> raise error in
      incr pos;
      code := (!code lsl 4) + digit
    done;
    !code
  in
  let first = read () in
  let second =
    if first < 0xd800 || first > 0xdbff then None
    else begin
      if !pos + 2 > String.length s || String.sub s !pos 2 <> "\\u" then raise error;
      pos := !pos + 2;
      Some (read ())
    end
  in
  match Moji.Utf16.scalar ~first ~second with
  | Error _ -> raise error
  | Ok scalar -> add_scalar buf (Uchar.to_int scalar)
