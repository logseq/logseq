let of_string_lossy = Moji.Utf8.of_string_lossy
let to_string = Moji.Utf8.to_string

let utf16_length s = of_string_lossy s |> Moji.measure Units |> Moji.length_to_int
let utf16_units s = Moji.Utf16.to_units (of_string_lossy s)

let truncate_utf16 s limit =
  let max_units = Result.get_ok (Moji.length_of_int Units limit) in
  Moji.truncate ~max_units (of_string_lossy s) |> to_string

let of_utf8 = of_string_lossy

let leading_space_width s =
  let d = String.get_utf_8_uchar s 0 in
  if Moji.Space.is_space Ecmascript (Uchar.utf_decode_uchar d) then Uchar.utf_decode_length d else 0
