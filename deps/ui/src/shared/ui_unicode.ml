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
