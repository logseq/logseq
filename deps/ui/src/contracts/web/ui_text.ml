let of_string = Moji.Utf16.of_js_string
let of_string_lossy = Moji.Utf16.of_js_string_lossy
let to_string = Moji.Utf16.to_js_string

let utf16_length = String.length
let utf16_units s = Array.init (String.length s) (fun i -> Char.code s.[i])

let of_utf8 s = Result.get_ok (Moji.Utf8.decode (Bytes.of_string s))

type host = Moji.utf16

(* All ECMAScript whitespace is in the BMP. *)
let leading_space_end s =
  let stop =
    if s = "" then 0
    else
      let cp = Char.code s.[0] in
      if Uchar.is_valid cp && Moji.Space.is_space Ecmascript (Uchar.of_int cp) then 1 else 0
  in
  Moji.offset_of_int Units stop |> Result.get_ok
