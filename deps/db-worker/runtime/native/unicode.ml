open Moji

let transform f s = Utf8.of_string_lossy s |> f |> Utf8.to_string
let nfc = transform (Normalize.apply NFC)
let nfkc = transform (Normalize.apply NFKC)
let nfd = transform (Normalize.apply NFD)
let lowercase = transform Case.lowercase
let uppercase = transform Case.uppercase
let trim = transform (Space.trim Ecmascript)
let triml = transform (Space.trim ~side:`Left Ecmascript)
let trimr = transform (Space.trim ~side:`Right Ecmascript)

let lowercase_source_range s =
  Unicode_common.lowercase_source_range (Utf8.of_string_lossy s)

let capitalize s =
  if s = "" then s
  else
    let width = Uchar.utf_decode_length (String.get_utf_8_uchar s 0) in
    uppercase (String.sub s 0 width)
    ^ lowercase (String.sub s width (String.length s - width))

let js_length s = Utf8.of_string_lossy s |> measure Units |> length_to_int
let utf16_units s = Utf8.of_string_lossy s |> Utf16.to_units
let of_utf16_units units = Utf16.of_units_lossy units |> Utf8.to_string

(* Round each UTF-16 endpoint down when it splits a surrogate pair. *)
let js_sub s start stop =
  let text = Utf8.of_string_lossy s in
  let prefix n =
    let max_units = length_of_int Units (max 0 n) |> Result.get_ok in
    truncate ~max_units text |> Utf8.to_string
  in
  let before = String.length (prefix start) in
  let through = prefix stop in
  if before >= String.length through then ""
  else String.sub through before (String.length through - before)
