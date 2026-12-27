type t = string

let of_string value =
  match Moji.Utf8.decode (Bytes.of_string value) with
  | Ok text -> Moji.Utf16.to_js_string text
  | Error _ -> value

let to_string value = value
