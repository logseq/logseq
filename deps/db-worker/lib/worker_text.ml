let high u = u >= 0xd800 && u <= 0xdbff
let low u = u >= 0xdc00 && u <= 0xdfff

let scalar_width units i =
  if high units.(i) && i + 1 < Array.length units && low units.(i + 1)
  then 2 else 1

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
  if Sys.backend_type <> Other "Melange" then bytes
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
  if Sys.backend_type <> Other "Melange" then String.length text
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
  if Sys.backend_type <> Other "Melange" then begin
    let length = String.length text in
    let truncated = ref false in
    let pos = ref 0 in
    let remaining = ref max_bytes in
    let units_used = ref 0 in
    while (not !truncated) && !pos < length do
      let decoded = String.get_utf_8_uchar text !pos in
      let cp = Uchar.to_int (Uchar.utf_decode_uchar decoded) in
      let bytes =
        if cp < 0x80 then 1
        else if cp < 0x800 then 2
        else if cp < 0x10000 then 3
        else 4
      in
      let unit_width = if cp < 0x10000 then 1 else 2 in
      if bytes > !remaining || !units_used + unit_width > max_units then
        truncated := true
      else begin
        pos := !pos + Uchar.utf_decode_length decoded;
        remaining := !remaining - bytes;
        units_used := !units_used + unit_width
      end
    done;
    if not !truncated then text
    else begin
      let output = Buffer.create (max 0 (min max_bytes length)) in
      pos := 0;
      remaining := max_bytes;
      units_used := 0;
      while !pos < length do
        let decoded = String.get_utf_8_uchar text !pos in
        let scalar = Uchar.utf_decode_uchar decoded in
        let cp = Uchar.to_int scalar in
        let bytes =
          if cp < 0x80 then 1
          else if cp < 0x800 then 2
          else if cp < 0x10000 then 3
          else 4
        in
        let unit_width = if cp < 0x10000 then 1 else 2 in
        if bytes <= !remaining && !units_used + unit_width <= max_units then begin
          Buffer.add_utf_8_uchar output scalar;
          pos := !pos + Uchar.utf_decode_length decoded;
          remaining := !remaining - bytes;
          units_used := !units_used + unit_width
        end else pos := length
      done;
      Buffer.contents output
    end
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
