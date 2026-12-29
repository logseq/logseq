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
let decode_utf8 = Unicode.decode_utf8
let utf8_length = Unicode.utf8_length
let truncate_utf8 = Unicode.truncate_utf8
