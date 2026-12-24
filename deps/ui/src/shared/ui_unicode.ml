(* Shared views receive UTF-16 units on Melange and UTF-8 bytes on native. *)
let melange = Sys.backend_type = Other "Melange"

let utf16_units s =
  if melange then Array.init (String.length s) (fun i -> Char.code s.[i])
  else
    let buffer = Buffer.create (String.length s * 2) in
    let rec loop i =
      if i < String.length s then begin
        let decoded = String.get_utf_8_uchar s i in
        Buffer.add_utf_16le_uchar buffer (Uchar.utf_decode_uchar decoded);
        loop (i + Uchar.utf_decode_length decoded)
      end
    in
    loop 0;
    let bytes = Buffer.contents buffer in
    Array.init (String.length bytes / 2) (fun i -> String.get_uint16_le bytes (2 * i))

let is_js_whitespace cp =
  match cp with
  | 0x09 | 0x0A | 0x0B | 0x0C | 0x0D | 0x20 | 0xA0 | 0x1680
  | 0x2028 | 0x2029 | 0x202F | 0x205F | 0x3000 | 0xFEFF -> true
  | cp -> cp >= 0x2000 && cp <= 0x200A

let code_point_at s pos =
  if melange then Char.code s.[pos], 1
  else
    let decoded = String.get_utf_8_uchar s pos in
    Uchar.to_int (Uchar.utf_decode_uchar decoded), Uchar.utf_decode_length decoded

let trim_left_js_whitespace s =
  let len = String.length s in
  let rec loop pos =
    if pos >= len then len
    else
      let cp, width = code_point_at s pos in
      if is_js_whitespace cp then loop (pos + width)
      else pos
  in
  let pos = loop 0 in
  String.sub s pos (len - pos)

let drop_js_whitespace s =
  if String.length s = 0 then s
  else
    let cp, width = code_point_at s 0 in
    if is_js_whitespace cp then
      String.sub s width (String.length s - width)
    else s

(* JavaScript truncates by UTF-16 unit. Native UTF-8 cannot represent a
   surrogate half, so stop before a scalar that would cross the budget. *)
let truncate_utf16 s max_units =
  if max_units < 0 then invalid_arg "Ui_unicode.truncate_utf16";
  if melange then
    if String.length s > max_units then String.sub s 0 max_units else s
  else
    let len = String.length s in
    let rec loop pos units =
      if pos >= len then s
      else
        let decoded = String.get_utf_8_uchar s pos in
        let scalar = Uchar.utf_decode_uchar decoded in
        let width = if Uchar.to_int scalar <= 0xFFFF then 1 else 2 in
        if units + width > max_units then String.sub s 0 pos
        else loop (pos + Uchar.utf_decode_length decoded) (units + width)
    in
    loop 0 0

let add_scalar buffer codepoint =
  match Sys.backend_type with
  | Native | Bytecode -> Buffer.add_utf_8_uchar buffer (Uchar.of_int codepoint)
  | Other "Melange" ->
      if codepoint <= 0xFFFF then Buffer.add_char buffer (Char.unsafe_chr codepoint)
      else begin
        Buffer.add_char buffer (Char.unsafe_chr (0xD800 + ((codepoint - 0x10000) lsr 10)));
        Buffer.add_char buffer (Char.unsafe_chr (0xDC00 + ((codepoint - 0x10000) land 0x3FF)))
      end
  | Other backend -> invalid_arg ("Ui_unicode: unsupported text backend " ^ backend)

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
  if first >= 0xd800 && first <= 0xdbff then begin
    if !pos + 2 > String.length s || String.sub s !pos 2 <> "\\u" then raise error;
    pos := !pos + 2;
    let second = read () in
    if second < 0xdc00 || second > 0xdfff then raise error;
    add_scalar buf (0x10000 + ((first - 0xd800) lsl 10) + second - 0xdc00)
  end else if not (Uchar.is_valid first) then raise error
  else add_scalar buf first
