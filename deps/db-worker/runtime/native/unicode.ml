(* Uunf always builds fresh output. A string is already normalized when no
   scalar decomposes, every scalar has canonical combining class zero, and no
   adjacent pair is a primary composite. Once nonzero combining classes are
   ruled out, canonical reordering cannot change adjacency, so the adjacent
   composite probe is sufficient. Malformed input still goes through Uunf to
   preserve its U+FFFD replacement behavior. *)
let normalization_may_change s =
  let len = String.length s in
  let rec scan previous i =
    if i >= len then false
    (* Adjacent ASCII bytes cannot compose. Keep the last one for a
       combining mark or other non-ASCII scalar at the boundary. *)
    else if previous < 0x80 && Char.code s.[i] < 0x80 then
      scan (Char.code s.[i]) (i + 1)
    else begin
      let decoded = String.get_utf_8_uchar s i in
      if not (Uchar.utf_decode_is_valid decoded) then true
      else begin
        let u = Uchar.utf_decode_uchar decoded in
        let cp = Uchar.to_int u in
        if previous >= 0 && Uunf.composite (Uchar.of_int previous) u <> None then true
        else if cp < 0x80 then scan cp (i + Uchar.utf_decode_length decoded)
        else if Array.length (Uunf.decomp u) <> 0 || Uunf.ccc u <> 0 then true
        else scan cp (i + Uchar.utf_decode_length decoded)
      end
    end
  in
  scan (-1) 0

let normalize_utf_8 form s =
  if normalization_may_change s then Uunf_string.normalize_utf_8 form s else s

let nfc s = normalize_utf_8 `NFC s
let nfkc s = normalize_utf_8 `NFKC s
let nfd s = normalize_utf_8 `NFD s

let decode_utf8 s =
  let rec loop i acc =
    if i = String.length s then List.rev acc
    else
      let decoded = String.get_utf_8_uchar s i in
      let cp = Uchar.to_int (Uchar.utf_decode_uchar decoded) in
      loop (i + Uchar.utf_decode_length decoded) (cp :: acc)
  in
  loop 0 []

let encode_utf8 cps =
  let buf = Buffer.create 64 in
  List.iter (fun cp -> Buffer.add_utf_8_uchar buf (Uchar.of_int cp)) cps;
  Buffer.contents buf

(* ASCII scalars occur densely even in otherwise non-ASCII search text.
   Query Uucp once for their exact casing properties instead of paying its
   compressed-trie lookup for every byte in a hot scan. *)
let ascii_case_data =
  Array.init 128 (fun cp ->
      let u = Uchar.of_int cp in
      (Uucp.Case.Map.to_lower u, Uucp.Case.is_case_ignorable u, Uucp.Case.is_cased u))

let rec buffer_add_uchars output = function
  | [] -> ()
  | u :: rest ->
      Buffer.add_utf_8_uchar output u;
      buffer_add_uchars output rest

let rec ascii_only s len i =
  i = len || (Char.code s.[i] < 0x80 && ascii_only s len (i + 1))

let rec followed_by_cased s len i =
  if i >= len then false
  else
    let decoded = String.get_utf_8_uchar s i in
    let u = Uchar.utf_decode_uchar decoded in
    if Uucp.Case.is_case_ignorable u then
      followed_by_cased s len (i + Uchar.utf_decode_length decoded)
    else Uucp.Case.is_cased u

let lowercase_buffer_at buf s len i =
  match !buf with
  | Some output -> output
  | None ->
      let output = Buffer.create len in
      (* Every scalar before the first change is valid and case-maps to
         itself, so its source bytes are already the lowercase output. *)
      Buffer.add_substring output s 0 i;
      buf := Some output;
      output

(* Unicode Final_Sigma ignores case-ignorable characters on either side. *)
let lowercase s =
  let len = String.length s in
  if ascii_only s len 0 then String.lowercase_ascii s
  else begin
    let buf = ref None in
    let i = ref 0 in
    let preceding = ref false in
    while !i < len do
      let decoded = String.get_utf_8_uchar s !i in
      let width = Uchar.utf_decode_length decoded in
      let cp = Uchar.to_int (Uchar.utf_decode_uchar decoded) in
      let u = Uchar.utf_decode_uchar decoded in
      let final_sigma =
        cp = 0x03A3 && !preceding && not (followed_by_cased s len (!i + width))
      in
      let mapped, case_ignorable, cased =
        if cp < 0x80 then ascii_case_data.(cp)
        else
          (Uucp.Case.Map.to_lower u, Uucp.Case.is_case_ignorable u, Uucp.Case.is_cased u)
      in
      let changed =
        final_sigma || not (Uchar.utf_decode_is_valid decoded)
        || (match mapped with `Self -> false | `Uchars _ -> true)
      in
      (match !buf, changed with
       | None, false -> ()
       | _ ->
           let output = lowercase_buffer_at buf s len !i in
           if final_sigma then Buffer.add_utf_8_uchar output (Uchar.of_int 0x03C2)
           else (match mapped with
             | `Self -> Buffer.add_utf_8_uchar output u
             | `Uchars mapped -> buffer_add_uchars output mapped));
      i := !i + width;
      preceding := if case_ignorable then !preceding else cased
    done;
    match !buf with
    | Some output -> Buffer.contents output
    | None -> s
  end

(* String.prototype.toUpperCase — per-codepoint full simple case mapping. *)
let uppercase (s : string) : string =
  decode_utf8 s
  |> List.concat_map (fun cp ->
         match Uucp.Case.Map.to_upper (Uchar.unsafe_of_int cp) with
         | `Self -> [ cp ]
         | `Uchars us -> List.map Uchar.to_int us)
  |> encode_utf8

(* ECMAScript WhiteSpace + LineTerminator code points. *)
let is_js_whitespace cp =
  match cp with
  | 0x0009 | 0x000A | 0x000B | 0x000C | 0x000D | 0x0020 | 0x00A0
  | 0x1680 | 0x2028 | 0x2029 | 0x202F | 0x205F | 0x3000 | 0xFEFF -> true
  | _ -> cp >= 0x2000 && cp <= 0x200A

(* Invalid byte input is outside the normal text contract, but keep the
   decoder/re-encoder behavior here so existing malformed imported bytes are
   still normalized to U+FFFD instead of leaking back out unchanged. *)
let rec drop_while_js_ws cps =
  match cps with
  | cp :: rest when is_js_whitespace cp -> drop_while_js_ws rest
  | _ -> cps

let trim_invalid (s : string) : string =
  match decode_utf8 s with
  | [] -> ""
  | cps ->
      let cps = List.rev (drop_while_js_ws (List.rev (drop_while_js_ws cps))) in
      encode_utf8 cps

let triml_invalid (s : string) : string =
  encode_utf8 (drop_while_js_ws (decode_utf8 s))

let trimr_invalid (s : string) : string =
  encode_utf8 (List.rev (drop_while_js_ws (List.rev (decode_utf8 s))))

let trim (s : string) : string =
  let len = String.length s in
  let first_non_ws = ref None in
  let end_after_non_ws = ref 0 in
  let pos = ref 0 in
  let invalid = ref false in
  while !pos < len do
    let decoded = String.get_utf_8_uchar s !pos in
    let valid = Uchar.utf_decode_is_valid decoded in
    let cp = Uchar.to_int (Uchar.utf_decode_uchar decoded) in
    let width = Uchar.utf_decode_length decoded in
    if not valid then invalid := true;
    if not (is_js_whitespace cp) then begin
      if Option.is_none !first_non_ws then first_non_ws := Some !pos;
      end_after_non_ws := !pos + width
    end;
    pos := !pos + width
  done;
  if !invalid then trim_invalid s
  else match !first_non_ws with
  | None -> ""
  | Some start ->
      if start = 0 && !end_after_non_ws = len then s
      else String.sub s start (!end_after_non_ws - start)

let triml (s : string) : string =
  let len = String.length s in
  let first_non_ws = ref None in
  let pos = ref 0 in
  let invalid = ref false in
  while !pos < len do
    let decoded = String.get_utf_8_uchar s !pos in
    let valid = Uchar.utf_decode_is_valid decoded in
    let cp = Uchar.to_int (Uchar.utf_decode_uchar decoded) in
    let width = Uchar.utf_decode_length decoded in
    if not valid then invalid := true;
    if Option.is_none !first_non_ws && not (is_js_whitespace cp) then
      first_non_ws := Some !pos;
    pos := !pos + width
  done;
  if !invalid then triml_invalid s
  else match !first_non_ws with
  | None -> ""
  | Some 0 -> s
  | Some start -> String.sub s start (len - start)

let trimr (s : string) : string =
  let len = String.length s in
  let end_after_non_ws = ref 0 in
  let pos = ref 0 in
  let invalid = ref false in
  while !pos < len do
    let decoded = String.get_utf_8_uchar s !pos in
    let valid = Uchar.utf_decode_is_valid decoded in
    let cp = Uchar.to_int (Uchar.utf_decode_uchar decoded) in
    let width = Uchar.utf_decode_length decoded in
    if not valid then invalid := true;
    if not (is_js_whitespace cp) then end_after_non_ws := !pos + width;
    pos := !pos + width
  done;
  if !invalid then trimr_invalid s
  else if !end_after_non_ws = len then s
  else if !end_after_non_ws = 0 then ""
  else String.sub s 0 !end_after_non_ws

let capitalize s =
  if s = "" then s
  else
    let width = Uchar.utf_decode_length (String.get_utf_8_uchar s 0) in
    uppercase (String.sub s 0 width)
    ^ lowercase (String.sub s width (String.length s - width))

(* String.length — UTF-16 code units: BMP 1, astral 2. *)
let js_length (s : string) : int =
  let len = String.length s in
  let rec loop i acc =
    if i >= len then acc
    else
      let decoded = String.get_utf_8_uchar s i in
      let cp = Uchar.to_int (Uchar.utf_decode_uchar decoded) in
      loop (i + Uchar.utf_decode_length decoded)
        (acc + if cp > 0xFFFF then 2 else 1)
  in
  loop 0 0

let utf16_units s =
  let len = String.length s in
  let count = js_length s in
  let units = Array.make count 0 in
  let rec loop i pos =
    if i < len then begin
      let decoded = String.get_utf_8_uchar s i in
      let cp = Uchar.to_int (Uchar.utf_decode_uchar decoded) in
      if cp <= 0xFFFF then begin
        units.(pos) <- cp;
        loop (i + Uchar.utf_decode_length decoded) (pos + 1)
      end else begin
        let cp' = cp - 0x10000 in
        units.(pos) <- 0xD800 lor (cp' lsr 10);
        units.(pos + 1) <- 0xDC00 lor (cp' land 0x3FF);
        loop (i + Uchar.utf_decode_length decoded) (pos + 2)
      end
    end
  in
  loop 0 0;
  units

let of_utf16_units units =
  let n = Array.length units in
  let buf = Buffer.create n in
  let add cp = Buffer.add_utf_8_uchar buf (Uchar.of_int cp) in
  let rec decode i =
    if i < n then begin
      let u = units.(i) in
      if u >= 0xD800 && u <= 0xDBFF && i + 1 < n
         && units.(i + 1) >= 0xDC00 && units.(i + 1) <= 0xDFFF then begin
        add (0x10000 + ((u - 0xD800) lsl 10) + (units.(i + 1) - 0xDC00));
        decode (i + 2)
      end
      else begin
        add (if u >= 0xD800 && u <= 0xDFFF then 0xFFFD else u);
        decode (i + 1)
      end
    end
  in
  decode 0;
  Buffer.contents buf

(* subs on UTF-16 units — a boundary inside an astral char keeps/drops
   the whole char (a lone surrogate is not encodable). *)
let js_sub (s : string) (start : int) (end_ : int) : string =
  let rec skip cps pos units =
    match cps with
    | [] -> cps, units
    | c :: rest ->
        let w = if c > 0xFFFF then 2 else 1 in
        if units + w > pos then cps, units else skip rest pos (units + w)
  in
  let cps = decode_utf8 s in
  let cps, u0 = skip cps start 0 in
  let rec take cps rem acc =
    match cps with
    | [] -> List.rev acc
    | c :: rest ->
        let w = if c > 0xFFFF then 2 else 1 in
        if w > rem then List.rev acc else take rest (rem - w) (c :: acc)
  in
  encode_utf8 (take cps (end_ - u0) [])
