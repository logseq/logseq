let high u = u >= 0xd800 && u <= 0xdbff
let low u = u >= 0xdc00 && u <= 0xdfff

let scalar_width units i =
  if high units.(i) && i + 1 < Array.length units && low units.(i + 1)
  then 2 else 1

type unit_cursor = {
  text : string;
  units : int array option;
  mutable pos : int;
  mutable pending_low : int;
  mutable units_read : int;
}

let native_utf8_strings = Sys.backend_type <> Other "Melange"

let make_unit_cursor text =
  {
    text;
    units = (if native_utf8_strings then None else Some (Unicode.utf16_units text));
    pos = 0;
    pending_low = -1;
    units_read = 0;
  }

(* Return -1 at end. UTF-16 units are non-negative, so the sentinel avoids
   one option allocation per scanned character. *)
let next_unit cursor =
  match cursor.units with
  | Some units ->
      if cursor.pos >= Array.length units then -1
      else begin
        let unit = units.(cursor.pos) in
        cursor.pos <- cursor.pos + 1;
        cursor.units_read <- cursor.units_read + 1;
        unit
      end
  | None ->
      if cursor.pending_low >= 0 then begin
        let unit = cursor.pending_low in
        cursor.pending_low <- -1;
        cursor.units_read <- cursor.units_read + 1;
        unit
      end
      else if cursor.pos >= String.length cursor.text then -1
      else begin
        let decoded = String.get_utf_8_uchar cursor.text cursor.pos in
        let cp = Uchar.to_int (Uchar.utf_decode_uchar decoded) in
        cursor.pos <- cursor.pos + Uchar.utf_decode_length decoded;
        cursor.units_read <- cursor.units_read + 1;
        if cp <= 0xFFFF then cp
        else begin
          let cp' = cp - 0x10000 in
          cursor.pending_low <- 0xDC00 lor (cp' land 0x3FF);
          0xD800 lor (cp' lsr 10)
        end
      end

(* JSON and EDN string escapes each supply one UTF-16 code unit. *)
let add_escape buf ~read ~next ~fail =
  let first = read () in
  let units =
    if high first then begin
      if next () <> '\\' || next () <> 'u' then fail "missing low surrogate";
      let second = read () in
      if not (low second) then fail "invalid low surrogate";
      [| first; second |]
    end else begin
      if low first then fail "unexpected low surrogate";
      [| first |]
    end
  in
  Buffer.add_string buf (Unicode.of_utf16_units units)

(* Only call on packed bytes, never on a Transit text argument. *)
let decode_utf8 bytes =
  if native_utf8_strings then bytes
  else
    (* Melange's String.get_utf_8_uchar copies the entire string on each
       call. Convert once per payload and scan the same byte array. *)
    let bytes = Bytes.of_string bytes in
    let length = Bytes.length bytes in
    let out = Buffer.create length in
    let rec loop i =
      if i = length then Buffer.contents out
      else
        let decoded = Bytes.get_utf_8_uchar bytes i in
        if not (Uchar.utf_decode_is_valid decoded) then invalid_arg "invalid UTF-8 payload";
        let cp = Uchar.to_int (Uchar.utf_decode_uchar decoded) in
        (* Melange represents chars as UTF-16 units, beyond Char.chr's byte range. *)
        if cp <= 0xffff then Buffer.add_char out (Char.unsafe_chr cp)
        else begin
          let n = cp - 0x10000 in
          Buffer.add_char out (Char.unsafe_chr (0xd800 + (n lsr 10)));
          Buffer.add_char out (Char.unsafe_chr (0xdc00 + (n land 1023)))
        end;
        loop (i + Uchar.utf_decode_length decoded)
    in
    loop 0

let utf8_length text =
  if native_utf8_strings then String.length text
  else
    let length = String.length text in
    let rec loop i acc =
      if i = length then acc
      else
        let u = Char.code text.[i] in
        let width =
          if high u && i + 1 < length && low (Char.code text.[i + 1])
          then 2 else 1
        in
        let bytes =
          if width = 2 then 4
          else if u < 0x80 then 1
          else if u < 0x800 then 2 else 3
        in
        loop (i + width) (acc + bytes)
    in
    loop 0 0

let truncate_utf8 ?(max_units = max_int) ~max_bytes text =
  if native_utf8_strings then begin
    let length = String.length text in
    let rec scan pos units remaining valid =
      if pos = length then text
      else
        let decoded = String.get_utf_8_uchar text pos in
        let scalar = Uchar.utf_decode_uchar decoded in
        let width = if Uchar.to_int scalar > 0xffff then 2 else 1 in
        let bytes = Uchar.utf_8_byte_length scalar in
        if bytes > remaining || units + width > max_units then
          (* A malformed prefix is normalized by the original UTF-16 slice. *)
          if valid then String.sub text 0 pos else Unicode.js_sub (String.sub text 0 pos) 0 units
        else
          scan (pos + Uchar.utf_decode_length decoded) (units + width)
            (remaining - bytes) (valid && Uchar.utf_decode_is_valid decoded)
    in
    scan 0 0 max_bytes true
  end else begin
    let units = Unicode.utf16_units text in
    let rec loop i remaining =
      if i = Array.length units then text
      else
        let width = scalar_width units i in
        let bytes =
          if width = 2 then 4
          else if units.(i) < 0x80 then 1
          else if units.(i) < 0x800 then 2 else 3 in
        if bytes > remaining || i + width > max_units then Unicode.js_sub text 0 i
        else loop (i + width) (remaining - bytes)
    in
    loop 0 max_bytes
  end
