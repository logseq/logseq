let nfc s = Uunf_string.normalize_utf_8 `NFC s
let nfkc s = Uunf_string.normalize_utf_8 `NFKC s
let nfd s = Uunf_string.normalize_utf_8 `NFD s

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

(* Unicode Final_Sigma ignores case-ignorable characters on either side. *)
let lowercase s =
  let rec followed_by_cased = function
    | [] -> false
    | cp :: rest ->
        let u = Uchar.of_int cp in
        if Uucp.Case.is_case_ignorable u then followed_by_cased rest
        else Uucp.Case.is_cased u
  in
  let buf = Buffer.create (String.length s) in
  let add = Buffer.add_utf_8_uchar buf in
  let rec loop preceding = function
    | [] -> Buffer.contents buf
    | cp :: rest ->
        let u = Uchar.of_int cp in
        if cp = 0x03A3 && preceding && not (followed_by_cased rest) then
          add (Uchar.of_int 0x03C2)
        else (match Uucp.Case.Map.to_lower u with
          | `Self -> add u
          | `Uchars mapped -> List.iter add mapped);
        loop (if Uucp.Case.is_case_ignorable u then preceding else Uucp.Case.is_cased u) rest
  in
  loop false (decode_utf8 s)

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

(* Walk only the ends of the UTF-8 string. A title can contain thousands
   of lines and passes through several trim calls during a single save. *)
let whitespace_at s i =
  let decoded = String.get_utf_8_uchar s i in
  if is_js_whitespace (Uchar.to_int (Uchar.utf_decode_uchar decoded))
  then Uchar.utf_decode_length decoded else 0

let rec skip_left s i =
  if i = String.length s then i
  else match whitespace_at s i with
    | 0 -> i
    | n -> skip_left s (i + n)

let rec skip_right s start stop =
  if stop <= start then start
  else
    let rec lead i =
      if i > start && Char.code s.[i] land 0xc0 = 0x80 then lead (i - 1) else i
    in
    let i = lead (stop - 1) in
    if i + whitespace_at s i = stop then skip_right s start i else stop

let slice s start stop =
  if start = 0 && stop = String.length s then s
  else String.sub s start (stop - start)

let trim s =
  let start = skip_left s 0 in
  slice s start (skip_right s start (String.length s))

let triml s = slice s (skip_left s 0) (String.length s)
let trimr s = slice s 0 (skip_right s 0 (String.length s))

let capitalize s =
  if s = "" then s
  else
    let width = Uchar.utf_decode_length (String.get_utf_8_uchar s 0) in
    uppercase (String.sub s 0 width)
    ^ lowercase (String.sub s width (String.length s - width))

(* String.length — UTF-16 code units: BMP 1, astral 2. *)
let js_length (s : string) : int =
  List.fold_left
    (fun acc cp -> acc + (if cp > 0xFFFF then 2 else 1))
    0 (decode_utf8 s)

let utf16_units s =
  decode_utf8 s
  |> List.concat_map (fun cp ->
         if cp <= 0xFFFF then [ cp ]
         else
           let cp = cp - 0x10000 in
           [ 0xD800 lor (cp lsr 10); 0xDC00 lor (cp land 0x3FF) ])
  |> Array.of_list

let of_utf16_units units =
  let n = Array.length units in
  let rec decode i acc =
    if i >= n then encode_utf8 (List.rev acc)
    else
      let u = units.(i) in
      if u >= 0xD800 && u <= 0xDBFF && i + 1 < n
         && units.(i + 1) >= 0xDC00 && units.(i + 1) <= 0xDFFF then
        let cp = 0x10000 + ((u - 0xD800) lsl 10) + (units.(i + 1) - 0xDC00) in
        decode (i + 2) (cp :: acc)
      else
        decode (i + 1) ((if u >= 0xD800 && u <= 0xDFFF then 0xFFFD else u) :: acc)
  in
  decode 0 []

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
