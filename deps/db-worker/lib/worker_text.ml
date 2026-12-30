let high u = u >= 0xd800 && u <= 0xdbff
let low u = u >= 0xdc00 && u <= 0xdfff

let scalar_width units i =
  if high units.(i) && i + 1 < Array.length units && low units.(i + 1)
  then 2 else 1

type unit_cursor = {
  text : string;
  mutable pos : int;
  mutable pending_low : int;
  mutable units_read : int;
}

let native_utf8_strings = Sys.backend_type <> Other "Melange"

let make_unit_cursor text =
  { text; pos = 0; pending_low = -1; units_read = 0 }

(* Read raw JS units directly, including unpaired surrogates. On Native
   stream UTF-8 without allocating an array for the whole search candidate.
   Return -1 at EOF to avoid an option allocation per unit. *)
let next_unit cursor =
  let unit =
    if cursor.pending_low >= 0 then begin
      let low = cursor.pending_low in
      cursor.pending_low <- -1;
      low
    end else if cursor.pos >= String.length cursor.text then -1
    else if not native_utf8_strings then begin
      let unit = (Char.code cursor.text.[cursor.pos] [@unicode.allow "Raw Melange UTF-16 search unit"]) in
      cursor.pos <- cursor.pos + 1;
      unit
    end else begin
      let decoded = String.get_utf_8_uchar cursor.text cursor.pos in
      let cp = Uchar.to_int (Uchar.utf_decode_uchar decoded) in
      cursor.pos <- cursor.pos + Uchar.utf_decode_length decoded;
      if cp <= 0xffff then cp
      else begin
        let pair = cp - 0x10000 in
        cursor.pending_low <- 0xdc00 lor (pair land 0x3ff);
        0xd800 lor (pair lsr 10)
      end
    end
  in
  if unit >= 0 then cursor.units_read <- cursor.units_read + 1;
  unit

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
