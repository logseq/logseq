open Moji

let transform f s = Utf8.of_string_lossy s |> f |> Utf8.to_string
let nfc = transform (Normalize.apply NFC)
let nfkc = transform (Normalize.apply NFKC)
let nfd = transform (Normalize.apply NFD)
let lowercase = transform Case.lowercase
let uppercase = transform Case.uppercase

(* Keep Moji's lossy decoding and whitespace rules, but avoid materializing
   the entire title again when only its edges need trimming. *)
let whitespace_at s i =
  let decoded = String.get_utf_8_uchar s i in
  if Space.is_space Ecmascript (Uchar.utf_decode_uchar decoded)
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

let trim_side side source =
  let s = Utf8.to_string (Utf8.of_string_lossy source) in
  let start = if side = `Right then 0 else skip_left s 0 in
  let stop = if side = `Left then String.length s else skip_right s start (String.length s) in
  slice s start stop

let trim = trim_side `Both
let triml = trim_side `Left
let trimr = trim_side `Right

include Unicode_common.Make (struct
  let of_string_lossy = Utf8.of_string_lossy
  let to_string = Utf8.to_string
  let decode = Utf8.of_string
end)

let capitalize s =
  if s = "" then s
  else
    let width = Uchar.utf_decode_length (String.get_utf_8_uchar s 0) in
    uppercase (String.sub s 0 width)
    ^ lowercase (String.sub s width (String.length s - width))

let js_length s = Utf8.of_string_lossy s |> measure Units |> length_to_int

(* Valid native text already uses byte indices. Check a boundary in constant
   time without constructing a second index for every imported file. *)
let utf8_byte_to_string_index s =
  let n = String.length s in
  fun pos ->
    if pos >= n then n
    else if pos < 0 || Char.code s.[pos] land 0xc0 = 0x80 then
      invalid_arg "Expected a UTF-8 scalar boundary"
    else pos

let utf16_units s = Utf8.of_string_lossy s |> Utf16.to_units

(* Round each UTF-16 endpoint down when it splits a surrogate pair. *)
let js_sub s start stop =
  let text = Utf8.of_string_lossy s in
  let prefix n =
    let max_units = length_of_int Units (max 0 n) |> Result.get_ok in
    truncate ~max_units text |> measure Bytes |> length_to_int
  in
  let first = prefix start and last = prefix stop in
  if first >= last then "" else String.sub (Utf8.to_string text) first (last - first)

let encode_utf8 s =
  if String.is_valid_utf_8 s then s else invalid_arg "invalid UTF-8 text"

let utf8_length = String.length

let truncate_utf8 ?max_units ~max_bytes s =
  (* Bound validation and allocation even for a malformed log payload.
     Include the whole scalar straddling the byte limit. *)
  let n = String.length s in
  let prefix = if max_bytes >= n - 3 then s else String.sub s 0 (max 0 max_bytes + 3) in
  let text = Utf8.of_string_lossy prefix in
  let clipped = Unicode_common.truncate_utf8 ?max_units ~max_bytes text in
  if prefix == s && clipped == text then s else Utf8.to_string clipped
