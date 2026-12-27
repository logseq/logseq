let lowercase_nfc value =
  Moji.Utf16.of_js_string value |> Result.get_ok
  |> Moji.Case.lowercase |> Moji.Normalize.apply NFC |> Moji.Utf16.to_js_string

let lookup_name value = lowercase_nfc (String.trim value)
