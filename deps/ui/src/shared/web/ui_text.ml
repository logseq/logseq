let of_string_lossy = Moji.Utf16.of_js_string_lossy
let to_string = Moji.Utf16.to_js_string

let utf16_length = String.length
let utf16_units s = Array.init (String.length s) (fun i -> Char.code s.[i])

(* JS substring and hashes operate on raw units, including lone surrogates. *)
let truncate_utf16 s limit =
  if String.length s > limit then String.sub s 0 limit else s

let of_utf8 s = Result.get_ok (Moji.Utf8.decode (Bytes.of_string s))

(* All ECMAScript whitespace is in the BMP. *)
let leading_space_width s =
  let cp = Char.code s.[0] in
  if Uchar.is_valid cp && Moji.Space.is_space Ecmascript (Uchar.of_int cp) then 1 else 0
